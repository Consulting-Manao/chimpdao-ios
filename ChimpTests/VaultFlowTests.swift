import Foundation
import SwiftUI
import Testing
@testable import ChimpDAO

/// Tranche 2, phase 4, étape 3 : machine à états du parcours du vault (mettre, retirer), avec le service factice (mêmes
/// tiroirs qu'Envoyer : Main a 400 XLM, Banana 120 XLM ; une position dans Main : 50.12 XLM pour 50 XLM mis le 22 sept.).
struct VaultFlowTests {
    private func model(
        _ action: VaultAction = .deposit,
        scenario: MockVaultService.Scenario = .normal,
        result: MockSendService.ResultScenario = .sent,
        drawerID: String? = nil
    ) async -> (VaultFlowModel, MockVaultService) {
        let service = MockVaultService(scenario: scenario, resultScenario: result, delay: .zero)
        service.send.authorizationWait = .milliseconds(500)
        let model = VaultFlowModel(service: service, action: action, initialDrawerID: drawerID, timing: .immediate)
        await model.loadIfNeeded()
        return (model, service)
    }

    private func quoted(_ model: VaultFlowModel, _ amount: Decimal) async {
        model.setAmount(amount)
        await model.refreshQuote()
    }

    private func reviewReady(
        _ action: VaultAction = .deposit, scenario: MockVaultService.Scenario = .normal,
        result: MockSendService.ResultScenario = .sent, amount: Decimal = 50
    ) async -> (VaultFlowModel, MockVaultService) {
        let (model, service) = await self.model(action, scenario: scenario, result: result)
        await quoted(model, amount)
        model.continueToReview()
        return (model, service)
    }

    private func isSent(_ model: VaultFlowModel) -> Bool {
        if case .finished(.sent) = model.stage { return true }
        return false
    }

    private func signWithPin(_ model: VaultFlowModel) async {
        model.confirmReview()
        await eventually { model.stage == .enteringPin }
        model.pinEntered("1234")
        model.scanCard()
    }

    private var pendingSend: PendingSend {
        PendingSend(
            trace: PaymentTrace(token: "xlm", from: "main", destination: "tom", units: 1, nonce: 1, preparedAtLedger: 1, expirationLedger: 121),
            recipient: "tom", recipientName: nil, drawerTitle: "Main account", asset: "xlm", amount: 1, signedAt: .now
        )
    }

    // MARK: Chargement, montant, devis

    @Test("Chargement : le vault, ses protocoles nommés, la position de Main avec ce qui a été mis et depuis quand")
    func load() async throws {
        let (model, _) = await model()
        #expect(model.loadPhase == .loaded)
        #expect(model.context?.vault.protocolChain == "DeFindex → Blend")
        let holding = try #require(model.context?.holding(drawerID: "main"))
        #expect(holding.value == Decimal(string: "50.12"))
        #expect(holding.change == Decimal(string: "0.12"))
        #expect(holding.basis?.since == MockVaultService.depositDate)
    }

    @Test("Mettre : devis « about N shares », pas assez depuis Banana (F3a), vérification impossible")
    func depositAmount() async {
        let (model, _) = await model()
        await quoted(model, 50)
        #expect(model.currentQuote?.action == .deposit)
        #expect(model.currentQuote?.minimumOut == nil, "Un dépôt ne fixe pas de minimum de parts")
        #expect(model.canReview)

        let (banana, _) = await self.model(drawerID: "0688")
        await quoted(banana, 250)
        #expect(banana.amountIssue == .insufficient(drawer: "Banana's wallet", available: 120, asset: .xlm))
        #expect(!banana.canReview)
    }

    @Test("Vault indisponible : F3b, rien ne se charge")
    func unavailable() async {
        let (model, _) = await model(scenario: .vaultUnavailable)
        #expect(model.loadPhase == .unavailable)
        #expect(!model.canReview)
    }

    @Test("Valeur invraisemblable : rien n'est affiché comme un montant")
    func implausible() async {
        let (model, _) = await model(scenario: .implausible)
        #expect(model.loadPhase == .failed)
        #expect(model.context == nil)
        #expect(VaultFlowModel.quoteIssue(for: YieldError.implausibleValue) == .implausible)
        #expect(VaultFlowModel.preparationIssue(for: YieldError.implausibleValue) == .implausible)
    }

    // MARK: Mettre, de bout en bout

    @Test("Mettre : vérification → PIN → tap → « Planted! » ; une seule préparation, une seule signature")
    func depositEndToEnd() async throws {
        let (model, service) = await reviewReady()
        #expect(model.draft?.amount == 50)
        model.confirmReview()
        model.confirmReview()
        await eventually { service.prepareCount > 0 }
        model.pinEntered("1234")
        #expect(model.stage == .scanning(.tapToSign), "Le scan démarre tout seul")
        await eventually { isSent(model) }
        guard case .finished(.sent(let receipt)) = model.stage else { Issue.record("pas envoyé"); return }
        #expect(receipt.summary.action == .deposit)
        #expect(receipt.summary.amount == 50)
        #expect(receipt.summary.drawerShortTitle == "Main")
        #expect(service.prepareCount == 1, "Impossible de préparer deux fois")
        #expect(service.signCount == 1)
        #expect(service.pendingSend == nil)
    }

    @Test("Annuler pendant le PIN, préparation en cours : elle est abandonnée, rien ne se rouvre")
    func cancelDuringPreparation() async {
        let (model, service) = await reviewReady(amount: 10)
        model.confirmReview()
        #expect(model.stage == .enteringPin, "Le PIN s'ouvre pendant la préparation")
        #expect(!model.isSigningLocked)
        model.cancelSigning()
        #expect(model.stage == .idle)
        // La préparation abandonnée finit quand même (annulée) : on attend qu'elle ait rendu la main.
        await eventually { service.prepareCount == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(model.stage == .idle, "La préparation abandonnée ne rouvre rien")
        #expect(model.preparationIssue == nil)
        #expect(service.signCount == 0)
    }

    // MARK: Retirer

    @Test("Retirer : le tiroir de la position est choisi ; plus que la position refusé ; « All » = toutes les parts")
    func withdrawAmount() async throws {
        let (model, _) = await model(.withdraw)
        #expect(model.selectedDrawer?.id == "main")
        #expect(model.drawers.map(\.id) == ["main"], "Seulement les tiroirs qui détiennent une position")
        #expect(model.available == Decimal(string: "50.12"))
        await quoted(model, 60)
        #expect(model.amountIssue == .moreThanPosition(available: Decimal(string: "50.12")!, asset: .xlm))
        model.setMax()
        await model.refreshQuote()
        #expect(model.withdrawAll)
        #expect(model.amountIssue == nil)
        let quote = try #require(model.currentQuote)
        #expect(quote.all)
        #expect(quote.expected == Decimal(string: "50.12"))
        #expect(quote.expectedOut?.units == 501_200_000, "Montant 128 bits intact à travers le service")
        #expect(quote.minimum == SwapUnits.amount(fromUnits: Slippage.minimum(of: 501_200_000, basisPoints: 50)))
    }

    @Test("Retirer : le vault a bougé avant la signature → rien n'est signé, nouveau devis, vérification à refaire")
    func withdrawPriceMoved() async throws {
        let (model, service) = await reviewReady(.withdraw, scenario: .priceMovesBeforeSigning, amount: 20)
        await eventually { model.quoteState != .loading }
        let quotesBefore = service.quoteCount
        let oldMinimum = try #require(model.draft?.quote.minimum)
        model.confirmReview()
        await eventually { model.amountMoved?.newDraft != nil && !model.isRefreshingQuote }
        #expect(model.stage == .idle)
        #expect(service.signCount == 0)
        #expect(service.quoteCount == quotesBefore + 1, "Un nouveau devis est demandé tout de suite")
        let moved = try #require(model.amountMoved, "Écran « le montant a bougé » (comme E4p)")
        #expect(moved.old == oldMinimum, "L'ancien minimum, barré")
        let newMinimum = try #require(moved.newDraft?.quote.minimum)
        #expect(newMinimum < oldMinimum)
        #expect(model.draft?.quote.minimum == oldMinimum, "Rien ne remplace le brouillon avant « See new amount »")
        model.acceptNewAmount()
        #expect(model.amountMoved == nil)
        #expect(model.draft?.quote.minimum == newMinimum, "Vérification complète avec le nouveau minimum")
        #expect(model.stage == .idle, "Jamais une signature directe")
        await signWithPin(model)
        await eventually { isSent(model) }
        #expect(isSent(model), "Il a fallu « Looks good » à nouveau")
    }

    /// Sur le mainnet, le vault prête tout : rien d'« inactif », mais un retrait désinvestit tout seul. L'app ne doit donc ni
    /// bloquer le retrait avant le contrat, ni annoncer « 0 XLM disponible » si le contrat refuse.
    @Test("Vault entièrement investi : le retrait n'est pas bloqué, et un refus n'annonce jamais « 0 XLM »")
    func fullyInvested() async throws {
        let (model, _) = await reviewReady(.withdraw, amount: 40)
        let ready = try #require(model.draft)
        let vault = VaultInfo(id: "C", name: "XLM vault", protocols: ["DeFindex", "Blend"], asset: .xlm, invested: 100, totalManaged: 100)
        #expect(vault.availableNow == 0)
        #expect(model.withdrawableNow == nil, "Un vault à parts ne limite rien d'avance")

        let draft = VaultDraft(drawer: ready.drawer, vault: vault, quote: ready.quote, network: ready.network)
        let locale = Locale(identifier: "en")
        #expect(VaultReviewView.message(for: .notEnoughLiquidity, draft: draft, locale: locale) == "The vault can't pay that much back right now. Nothing was signed.")
        #expect(VaultReviewView.message(for: .notEnoughLiquidity, draft: ready, locale: locale) != VaultReviewView.message(for: .notEnoughLiquidity, draft: draft, locale: locale))
    }

    @Test("Retirer : argent prêté sur Blend → message, « Take out 30 XLM » remet le disponible ; le retrait passe ensuite")
    func withdrawLentOut() async throws {
        let (model, service) = await reviewReady(.withdraw, scenario: .lentOut, amount: 40)
        #expect(model.amountIssue == nil, "40 XLM ≤ la position : rien n'est refusé avant le contrat")
        model.confirmReview()
        await eventually { model.preparationIssue != nil }
        #expect(model.preparationIssue == .notEnoughLiquidity)
        #expect(service.signCount == 0)
        let draft = try #require(model.draft)
        #expect(draft.vault.availableNow == MockVaultService.availableWhenLentOut)
        model.takeOutAvailableNow()
        #expect(model.isReviewPresented == false, "Retour au montant")
        #expect(model.amount.value == MockVaultService.availableWhenLentOut)
        await model.refreshQuote()
        model.continueToReview()
        #expect(model.preparationIssue == nil)
        await signWithPin(model)
        await eventually { isSent(model) }
        #expect(isSent(model))
    }

    // MARK: Issues incertaines

    private func isWaiting(_ model: VaultFlowModel) -> Bool {
        if case .finished(.waiting) = model.stage { return true }
        return false
    }

    /// Revues de sécurité F7 (gardé avant l'envoi) et F3 (même autorisation renvoyée), pour le vault DeFindex et le prêt
    /// XOXNO, dont le service est distinct.
    @Test("Vault signé : gardé avant l'envoi ; retenu, la même autorisation renvoyée (DeFindex et XOXNO), jamais après un redémarrage ; refusé, « Nothing was moved » à l'expiration ; incertain, gardé avec le minimum")
    func pendingVault() async throws {
        let service = MockVaultService(resultScenario: .withheld, delay: .milliseconds(100))
        service.send.authorizationWait = .seconds(30)
        let model = VaultFlowModel(service: service, action: .deposit, timing: .immediate)
        await model.loadIfNeeded()
        await quoted(model, 10)
        model.continueToReview()
        await signWithPin(model)
        await eventually { if case .sending = model.stage { true } else { false } }
        #expect(service.pendingSend?.vault?.action == "deposit", "Gardé avant l'envoi")
        await eventually { isWaiting(model) }
        #expect(!model.canTryAgain, "Pas de nouvelle signature tant que la première peut servir")
        #expect(model.canResend)

        let reopened = VaultFlowModel(service: service, action: .deposit, timing: .immediate)
        await reopened.loadIfNeeded()
        await eventually { isWaiting(reopened) }
        #expect(!reopened.canResend && !reopened.canTryAgain, "Après un redémarrage, on attend l'expiration")

        model.resend()
        await eventually { service.submitted.count == 2 || service.prepareCount > 1 }
        #expect(service.signCount == 1, "Aucune nouvelle signature")
        #expect(service.prepareCount == 1, "Aucune nouvelle préparation")
        #expect(service.submitted.count == 2 && service.submitted.last == service.submitted.first, "Exactement la même autorisation signée")
        await eventually { isSent(model) }
        #expect(service.pendingSend == nil)

        let lending = MockLendingService(resultScenario: .withheld, delay: .zero)
        lending.send.authorizationWait = .seconds(30)
        let withdraw = VaultFlowModel(service: lending, action: .withdraw, timing: .immediate)
        await withdraw.loadIfNeeded()
        await quoted(withdraw, 5)
        withdraw.continueToReview()
        await signWithPin(withdraw)
        await eventually { isWaiting(withdraw) }
        #expect(withdraw.isLending && withdraw.canResend && !withdraw.canTryAgain)
        withdraw.resend()
        await eventually { lending.submitted.count == 2 || lending.prepareCount > 1 }
        #expect(lending.send.signCount == 1 && lending.prepareCount == 1)
        #expect(lending.submitted.count == 2 && lending.submitted.last == lending.submitted.first)
        await eventually { isSent(withdraw) }

        let (refused, refusedService) = await reviewReady(result: .rejectedThenNothingSent)
        await signWithPin(refused)
        await eventually { isWaiting(refused) }
        #expect(!refused.canTryAgain)
        await eventually { refused.stage == .finished(.nothingSent) }
        #expect(refusedService.pendingSend == nil)
        #expect(refused.canTryAgain)

        let (unsure, unsureService) = await reviewReady(.withdraw, result: .undetermined, amount: 20)
        await signWithPin(unsure)
        await eventually { unsure.stage == .finished(.undetermined) }
        let pending = try #require(unsureService.pendingSend)
        #expect(pending.vault?.action == "withdraw")
        #expect(pending.vault?.minimumReceived == unsure.draft?.quote.minimum)
        #expect(pending.recipient == MockVaultService.vaultAddress)
        #expect(!unsure.canTryAgain)
    }

    @Test("Au lancement : une opération de vault en attente est vérifiée, sans rien préparer ; un envoi en attente bloque tout jusqu'à « Check again » (F3c)")
    func pendingAtLaunch() async {
        let service = MockVaultService(delay: .zero)
        var waiting = pendingSend
        waiting.vault = PendingVault(action: "deposit", vaultName: "DeFindex XLM", shares: 49, minimumReceived: nil)
        service.pendingSend = waiting
        let resumed = VaultFlowModel(service: service, action: .deposit, timing: .immediate)
        await resumed.loadIfNeeded()
        #expect(resumed.resumedPending)
        #expect(isSent(resumed))
        #expect(resumed.summary?.action == .deposit)
        #expect(service.prepareCount == 0)

        let blocking = MockVaultService(delay: .zero)
        blocking.pendingSend = pendingSend
        let model = VaultFlowModel(service: blocking, action: .deposit, timing: .immediate)
        await model.loadIfNeeded()
        #expect(model.blockedByPendingPayment)
        await quoted(model, 10)
        #expect(!model.canReview)
        await model.checkPendingPayment()
        #expect(!model.blockedByPendingPayment)
        #expect(model.canReview)
    }
}
