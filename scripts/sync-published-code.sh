#!/bin/bash
# Recopie dans l'app le code publié de chaque réseau (tête et historique des wasm de la Pocket et du Main account) depuis
# les enregistrements de chimpdao-contracts, que son Makefile écrit à chaque épinglage. À relancer après chaque
# épinglage ; `NetworkConfigTests` échoue tant qu'ils diffèrent. CHIMP_CONTRACTS : le dépôt des contrats, s'il n'est pas
# à côté de celui-ci.
set -euo pipefail
cd "$(dirname "$0")/.."
records="${CHIMP_CONTRACTS:-../chimpdao-contracts}/.config/stellar"

# $1 : le nom Swift, $2 : pocket ou account, $3 : testnet ou mainnet.
emit() {
    printf '    static let %s = PublishedCode(\n        head: "%s",\n        history: [\n' "$1" "$(cat "$records/$2_wasm_hash_$3")"
    sed 's/.*/            "&",/' "$records/$2_wasm_history_$3"
    printf '        ]\n    )\n'
}

{
    echo '// Généré par `scripts/sync-published-code.sh` depuis `chimpdao-contracts/.config/stellar/` : ne pas modifier à la'
    echo '// main. `NetworkConfigTests` échoue tant que ce fichier et ces enregistrements diffèrent.'
    echo
    echo 'extension PublishedCode {'
    emit testnetPocket pocket testnet
    emit testnetAccount account testnet
    emit mainnetPocket pocket mainnet
    emit mainnetAccount account mainnet
    echo '}'
} > Chimp/Config/PublishedCode.swift
