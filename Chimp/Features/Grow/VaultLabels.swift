import Foundation

extension IntegrationConfig.DeFindexVault {
    /// « DeFindex XLM » (maquette I1g.1 : VAULT), et la chaîne des protocoles « DeFindex → Blend » (PROTOCOLS). Un vault à
    /// plusieurs stratégies : « DeFindex → Sentora, Gami, Blend, Precept » (l'avertissement les reprend après « on »).
    var label: ActivityRecord.VaultLabel {
        let runner = underlyingProtocols.first ?? "DeFindex"
        let lenders = underlyingProtocols.dropFirst().joined(separator: ", ")
        return ActivityRecord.VaultLabel(name: "\(runner) \(assetCode)", protocols: lenders.isEmpty ? runner : "\(runner) → \(lenders)")
    }
}

extension XoxnoAdapter {
    /// « XOXNO USDC », « XOXNO XLM », via « XOXNO ».
    var label: ActivityRecord.VaultLabel {
        ActivityRecord.VaultLabel(name: "XOXNO \(asset.code)", protocols: "XOXNO")
    }
}

extension IntegrationConfig.Sentora {
    /// « Sentora USDC », via « Sentora ».
    var label: ActivityRecord.VaultLabel {
        ActivityRecord.VaultLabel(name: name, protocols: "Sentora")
    }
}

extension IntegrationConfig.Solv {
    /// « Solv xSolvBTC », via « Solv ».
    var label: ActivityRecord.VaultLabel {
        ActivityRecord.VaultLabel(name: name, protocols: "Solv")
    }
}

extension ChimpNetworkConfig {
    /// Le pot d'un lieu à positions (adresse d'un vault, ou de la réserve XOXNO pour l'actif de ce code) ; le vault XLM pour
    /// un lieu inconnu, comme avant qu'il y ait plusieurs pots.
    func potMark(place: String, assetCode: String?) -> ChimpPotProtocol {
        if place == integrations?.xoxno?.pool, let mark = assetCode.flatMap(ChimpPotProtocol.xoxno) { return mark }
        if place == integrations?.sentora?.vault { return .sentora }
        if place == integrations?.solv?.vault { return .solv }
        return integrations?.defindexVaults.first { $0.vault == place }.flatMap { .defindex($0.assetCode) } ?? .defindex
    }

    /// Les vaults de ce réseau, par adresse : pour reconnaître un dépôt ou un retrait relu sur la chaîne.
    var vaultLabels: [String: ActivityRecord.VaultLabel] {
        var labels = Dictionary(uniqueKeysWithValues: (integrations?.defindexVaults ?? []).map { ($0.vault, $0.label) })
        // XOXNO : un dépôt envoie l'actif à la réserve commune (une pour tous ses marchés), un retrait le fait revenir de
        // la réserve. L'actif est celui du transfert.
        if let xoxno = integrations?.xoxno { labels[xoxno.pool] = ActivityRecord.VaultLabel(name: "XOXNO", protocols: "XOXNO") }
        // Sentora : le vault garde l'actif lui-même.
        if let sentora = integrations?.sentora { labels[sentora.vault] = sentora.label }
        return labels
    }
}
