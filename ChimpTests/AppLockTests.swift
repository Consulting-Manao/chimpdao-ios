import Foundation
import LocalAuthentication
import SwiftUI
import Testing
import stellarsdk
@testable import ChimpDAO

/// Le verrou de l'app, obligatoire dès qu'un compte est ouvert : un Face ID à l'ouverture ouvre aussi la graine du compte de
/// frais pour la session, le passage en arrière-plan la referme. Aucun verrou sans compte ouvert, toujours « Use iPhone
/// passcode » en plus de Face ID, jamais sur un simple passage « inactif » (feuille NFC, feuille passkey).
struct AppLockTests {
    /// Face ID factice : répond ce qu'on lui dit, compte les demandes (Face ID et code séparément).
    private final class FakeAuthenticator: DeviceAuthenticator {
        var lockKind: DeviceLockKind = .faceID
        var results: [DeviceAuthenticationResult] = []
        private(set) var faceIDRequests = 0
        private(set) var passcodeRequests = 0

        func kind() -> DeviceLockKind { lockKind }

        func authenticate(reason: String, context: LAContext) async -> DeviceAuthenticationResult {
            faceIDRequests += 1
            return results.isEmpty ? .success : results.removeFirst()
        }

        func authenticateWithPasscode(reason: String, context: LAContext) async -> DeviceAuthenticationResult {
            passcodeRequests += 1
            return results.isEmpty ? .success : results.removeFirst()
        }
    }

    private let leo = Fixture.otherAccount
    private let shop = "CCDO6JSHOPACCOUNTXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXDDYB"

    /// Léo affiché, Shop ouvert à côté.
    private func wallet(withShop: Bool = false) -> LocalWallet {
        LocalWallet(
            firstName: "Léo", tourSeen: true,
            account: SavedAccount(address: leo, cards: []),
            otherAccounts: withShop ? [SavedAccount(address: shop, cards: [], firstName: "Shop")] : nil
        )
    }

    /// Chaque test a son propre coffre : le verrou d'un test ne bloque jamais les graines d'un autre.
    private func make(_ wallet: LocalWallet, _ face: FakeAuthenticator) -> (AppLock, AppSession, FeeKeyVault) {
        let session = AppSession(store: InMemoryLocalWalletStore(wallet), config: .testnet)
        let vault = FeeKeyVault()
        return (AppLock(session: session, authenticator: face, vault: vault), session, vault)
    }

    // MARK: Chimp Admin

    @Test("Chimp Admin : verrouillée à chaque ouverture, même sans compte")
    func adminAppAlwaysLocked() async {
        let face = FakeAuthenticator()
        let session = AppSession(store: InMemoryLocalWalletStore(LocalWallet()), config: .testnet)
        let lock = AppLock(session: session, authenticator: face, alwaysLocked: true, vault: FeeKeyVault())
        #expect(lock.isEnabled && lock.isLocked, "Verrouillée au lancement, sans compte")
        await lock.didBecomeActive()
        #expect(!lock.isLocked && face.faceIDRequests == 1)
        lock.didEnterBackground()
        #expect(lock.isLocked, "De nouveau verrouillée au retour d'arrière-plan")
        await lock.didBecomeActive()
        #expect(!lock.isLocked && face.faceIDRequests == 2)
    }

    // MARK: Changer de réseau

    /// Le propriétaire est vérifié par Face ID ou son code, depuis le dernier arrière-plan : c'est cela seul qu'un changement
    /// de réseau garde. Une app jamais déverrouillée (pas de compte, donc pas de verrou), même avec un compte ouvert d'un tap
    /// depuis, arrive verrouillée sur un réseau qui en a un (F-dc1bd94e66). `verifyOwner` demande Face ID même sans compte,
    /// une fois, et jamais sans code sur l'iPhone.
    @Test("Changer de réseau garde l'app ouverte seulement si son propriétaire a donné Face ID ou son code depuis le dernier arrière-plan")
    func aNetworkSwitchKeepsOnlyAVerifiedOwner() async throws {
        let face = FakeAuthenticator()
        let vault = FeeKeyVault()
        let mainnet = { (previous: AppLock) in
            AppLock(session: AppSession(store: InMemoryLocalWalletStore(self.wallet()), config: .mainnet), authenticator: face, vault: vault, following: previous)
        }
        let empty = AppSession(store: InMemoryLocalWalletStore(LocalWallet(tourSeen: true)), config: .testnet)
        let lock = AppLock(session: empty, authenticator: face, vault: vault)
        try empty.signIn(account: shop, card: SavedCard(publicKey: "04", chip: "infineon2Go"))
        await lock.accountDidChange()
        #expect(!lock.isLocked && !lock.ownerVerified, "Ouverte d'un tap, sans verrou avant : rien n'a prouvé qui tient l'iPhone")
        #expect(mainnet(lock).isLocked)

        face.results = [.cancelled]
        let cancelled = await lock.verifyOwner()
        let verified = await lock.verifyOwner()
        let again = await lock.verifyOwner()
        #expect(!cancelled && verified && again && face.faceIDRequests == 2, "Une fois jusqu'au prochain arrière-plan")
        let next = mainnet(lock)
        #expect(!next.isLocked && next.ownerVerified, "Vérifié : l'app ouverte le reste, et au retour aussi")
        #expect(!mainnet(next).isLocked)

        lock.didEnterBackground()
        #expect(mainnet(lock).isLocked)
        await lock.didBecomeActive()
        #expect(!lock.isLocked && !mainnet(lock).isLocked && face.faceIDRequests == 3, "Le Face ID du déverrouillage vérifie aussi")

        lock.didEnterBackground()
        let leaving = Task { await lock.verifyOwner() }
        while !lock.ownerVerified { await Task.yield() }
        lock.didEnterBackground()
        #expect(await !leaving.value, "Quittée pendant que les graines s'ouvrent : rien n'est prouvé au retour")

        face.lockKind = .unavailable
        let withoutPasscode = await lock.verifyOwner()
        #expect(!withoutPasscode && face.faceIDRequests == 4, "Sans code sur l'iPhone, rien ne prouve qui le tient")
    }

    // MARK: Une session

    /// L'histoire d'une session : lancement verrouillé (une demande de graine attend, sans rien montrer), un Face ID ouvre
    /// l'app et la graine, aucune autre demande pendant la session (feuille NFC, feuille passkey, changement de compte),
    /// l'arrière-plan oublie la graine et reverrouille, un Face ID la redonne.
    @Test("Un Face ID à l'ouverture ouvre l'app et la graine du compte de frais pour la session ; l'arrière-plan les referme")
    func oneFaceIDPerSession() async throws {
        let face = FakeAuthenticator()
        let (lock, session, vault) = make(wallet(withShop: true), face)
        let seed = Data(repeating: 7, count: 32)
        try vault.save(seed: seed, credential: Data([1]), for: leo)
        defer { vault.forget(leo) }
        vault.close(locked: true)
        #expect(lock.isEnabled && lock.isLocked, "Un compte ouvert : verrouillé au lancement, sans réglage")
        #expect(vault.seeds[leo] == nil)

        // Une opération qui reprend au lancement (un envoi en attente) attend le déverrouillage.
        var answered = false
        let waiting = Task {
            defer { answered = true }
            return try await vault.seed(for: leo)
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(!answered, "Rien ne s'ouvre tant que l'app est verrouillée")
        await lock.didBecomeActive()
        #expect(!lock.isLocked && face.faceIDRequests == 1)
        #expect(try await waiting.value == seed, "Ouverte par le Face ID du déverrouillage")
        #expect(vault.seeds[leo] == seed && vault.isOpen)

        // Feuille NFC, feuille passkey : l'app devient inactive puis active, jamais « arrière-plan ».
        await lock.didBecomeActive()
        try session.switchAccount(to: shop)
        await lock.accountDidChange()
        try session.switchAccount(to: leo)
        await lock.accountDidChange()
        #expect(!lock.isLocked && face.faceIDRequests == 1, "Aucun second Face ID pendant la session")
        #expect(try await vault.seed(for: leo) == seed)

        lock.didEnterBackground()
        #expect(lock.isLocked && vault.seeds[leo] == nil && !vault.isOpen, "L'arrière-plan oublie la graine")
        await lock.didBecomeActive()
        #expect(!lock.isLocked && face.faceIDRequests == 2 && vault.seeds[leo] == seed)

        // Revue : retour à l'écran d'accueil pendant que les graines s'ouvrent ; l'ouverture finie après est jetée.
        lock.didEnterBackground()
        let opening = Task { await vault.open(context: LAContext()) }
        await Task.yield()
        vault.close(locked: true)
        await opening.value
        #expect(vault.seeds[leo] == nil && !vault.isOpen && vault.isLocked, "Rien d'ouvert derrière l'écran de verrouillage")
    }

    /// Le trousseau ne garde que le chiffré et l'adresse ; une graine gardée en clair par une version d'avant est scellée
    /// au premier déverrouillage, sans changer d'adresse. (Le simulateur n'a pas d'enclave : la clé y est logicielle, ce
    /// test voit le chiffrement, pas Face ID.)
    @Test("La graine n'est jamais gardée en clair ; celle d'une version d'avant est scellée au premier déverrouillage")
    func seedIsSealed() async throws {
        let face = FakeAuthenticator()
        let (lock, _, vault) = make(wallet(withShop: true), face)
        let seed = Data(repeating: 9, count: 32), older = Data(repeating: 4, count: 32)
        let address = try FeeKey.keyPair(seed: seed).accountId, olderAddress = try FeeKey.keyPair(seed: older).accountId
        defer { vault.forget(leo); vault.forget(shop) }

        try vault.save(seed: seed, credential: Data([1]), for: leo)
        let item = try #require(FeeKeyStore.item(leo))
        #expect(item.isSealed && item.data != seed && item.data.range(of: seed) == nil, "Le chiffré seul")
        #expect(FeeKeyStore.address(for: leo) == address, "L'adresse se lit sans rien ouvrir")
        #expect(try FeeKeyStore.open(item.data, context: nil) == seed)

        // Une graine d'avant : 32 octets en clair, sans adresse.
        let legacy: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: FeeKeyStore.service, kSecAttrAccount: shop,
            kSecAttrSynchronizable: kCFBooleanFalse as Any, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData: older,
        ]
        #expect(SecItemAdd(legacy as CFDictionary, nil) == errSecSuccess)
        #expect(FeeKeyStore.item(shop)?.isSealed == false && FeeKeyStore.address(for: shop) == olderAddress)

        vault.close(locked: true)
        await lock.didBecomeActive()
        let sealed = try #require(FeeKeyStore.item(shop))
        #expect(sealed.isSealed && sealed.data.range(of: older) == nil && sealed.address == olderAddress)
        #expect(vault.seeds[shop] == older && vault.seeds[leo] == seed)

        // Code retiré puis remis : iOS a effacé la clé de l'enclave. Une graine d'avant la scelle sous une nouvelle clé ;
        // celle de Léo, scellée sous l'ancienne, est oubliée au lieu de rester « verrouillée » pour toujours : sa passkey
        // la redonnera.
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: Data("com.consulting-manao.chimp.fee.wrap".utf8)] as CFDictionary)
        vault.forget(shop)
        #expect(SecItemAdd(legacy as CFDictionary, nil) == errSecSuccess)
        lock.didEnterBackground()
        await lock.didBecomeActive()
        #expect(FeeKeyStore.item(leo) == nil && vault.seeds[leo] == nil)
        #expect(FeeKeyStore.item(shop)?.isSealed == true && vault.seeds[shop] == older)
    }

    @Test("Aucun compte ouvert (A1, onboarding) : jamais de verrou ; le compte né ne reverrouille pas l'app ouverte")
    func noAccountNoLock() async throws {
        let face = FakeAuthenticator()
        let (lock, session, vault) = make(LocalWallet(), face)
        #expect(!lock.isEnabled && !lock.isLocked)
        lock.didEnterBackground()
        await lock.didBecomeActive()
        #expect(!lock.isLocked && face.faceIDRequests == 0)

        let card = SavedCard(publicKey: MockChipReader.secp256k1Key.hex, chip: "infineon2Go", tokenID: 7, pocket: nil, name: "Banana", color: "banana")
        try session.signIn(account: leo, card: card)
        await lock.accountDidChange()
        #expect(lock.isEnabled && !lock.isLocked && !vault.isLocked && face.faceIDRequests == 0)
        lock.didEnterBackground()
        #expect(lock.isLocked && vault.isLocked, "Dès qu'un compte est ouvert, l'arrière-plan verrouille")
    }

    @Test("Déconnexion du dernier compte, « Erase everything » : plus de compte, plus de verrou")
    func noAccountLeftNoLock() async throws {
        let face = FakeAuthenticator()
        let (lock, session, vault) = make(wallet(), face)
        #expect(lock.isLocked)
        try session.eraseEverything()
        await lock.accountDidChange()
        #expect(!lock.isLocked && !lock.isEnabled && !vault.isLocked)

        let (other, otherSession, _) = make(wallet(), face)
        await other.didBecomeActive()
        try otherSession.disconnect()
        await other.accountDidChange()
        #expect(!other.isEnabled && !other.isLocked)
    }

    @Test("Face ID annulé : reste verrouillé, la graine fermée, pas de nouvelle fenêtre en boucle")
    func cancelKeepsLockedWithoutLoop() async {
        let face = FakeAuthenticator()
        face.results = [.cancelled]
        let (lock, _, vault) = make(wallet(), face)
        await lock.didBecomeActive()
        await lock.didBecomeActive()
        #expect(lock.isLocked && vault.isLocked && !vault.isOpen && face.faceIDRequests == 1)
    }

    // MARK: Code de l'iPhone

    @Test("« Use iPhone passcode » : le code directement, sans Face ID ; annulé, Face ID reste possible")
    func passcodeDirectly() async {
        let face = FakeAuthenticator()
        face.results = [.cancelled, .success]
        let (lock, _, vault) = make(wallet(), face)
        await lock.unlockWithPasscode()
        #expect(lock.isLocked)
        await lock.unlockWithPasscode()
        #expect(!lock.isLocked && vault.isOpen)
        #expect(face.passcodeRequests == 2 && face.faceIDRequests == 0)
    }

    @Test("Échec technique : reste verrouillé, détail gardé pour « Technical details »")
    func failureKeepsDetail() async {
        let face = FakeAuthenticator()
        face.results = [.failed("-8: Biometry lockout")]
        let (lock, _, _) = make(wallet(), face)
        await lock.unlock()
        #expect(lock.isLocked && lock.lastFailure == "-8: Biometry lockout")
    }

    @Test("Plus de code sur l'iPhone : rien ne prouve qui ouvre l'app, elle reste verrouillée, Chimp Admin comme ChimpDAO")
    func passcodeRemoved() async {
        for alwaysLocked in [false, true] {
            let face = FakeAuthenticator()
            face.lockKind = .unavailable
            let session = AppSession(store: InMemoryLocalWalletStore(wallet()), config: .testnet)
            let vault = FeeKeyVault()
            let lock = AppLock(session: session, authenticator: face, alwaysLocked: alwaysLocked, vault: vault)
            await lock.didBecomeActive()
            await lock.unlock()
            await lock.unlockWithPasscode()
            #expect(lock.isLocked && vault.isLocked && !vault.isOpen)
            #expect(face.faceIDRequests == 0 && face.passcodeRequests == 0)
        }
    }

    @Test("Écran de verrouillage : bouton biométrique selon l'iPhone, code seul sans biométrie")
    func lockScreenButtons() {
        #expect(AppLockView.biometryTitle(.faceID) == "Unlock with Face ID")
        #expect(AppLockView.biometryTitle(.touchID) == "Unlock with Touch ID")
        #expect(AppLockView.biometryTitle(.passcode) == nil)
        #expect(AppLockView.biometryTitle(.unavailable) == nil)
    }
}
