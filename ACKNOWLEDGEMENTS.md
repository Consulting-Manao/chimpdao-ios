# Acknowledgements

## Fee account

Each holder pays their own network fees from a small Stellar account that only their passkey unlocks.
Two projects showed the way.

- **[Manatee Wallet](https://github.com/lightsail-network/manatee-wallet)** by Lightsail Network (MIT).
  Its *Relay account* pays a wallet's fees from a separate balance. Its rules are the model for ours: keep a
  small balance, return the excess to the main account once the relay account has been quiet for a while,
  and ask for a top-up when it runs low. See its
  [README](https://github.com/lightsail-network/manatee-wallet/blob/main/README.md),
  [`spec/formats.md`](https://github.com/lightsail-network/manatee-wallet/blob/main/spec/formats.md),
  [`packages/chain/src/wallet/money.ts`](https://github.com/lightsail-network/manatee-wallet/blob/main/packages/chain/src/wallet/money.ts)
  and [`app/src/wallet/real/relay.ts`](https://github.com/lightsail-network/manatee-wallet/blob/main/app/src/wallet/real/relay.ts).
  Our thresholds are our own (5 XLM kept, excess of 1 XLM or more returned after 24 quiet ledgers).
- **[Ghostsig](https://ghostsig.dev)** uses a passkey's PRF output as the master secret of a Stellar key.
  The app does the same, with its own PRF input (`chimpdao:fee:v1`), and derives the key with SLIP-10
  ed25519 at the [SEP-5](https://github.com/stellar/stellar-protocol/blob/master/ecosystem/sep-0005.md)
  path `m/44'/148'/0'`. Its tests pin vectors computed with Ghostsig's `deriveKey` and
  [SEP-52](https://github.com/stellar/stellar-protocol/blob/master/ecosystem/sep-0052.md)'s Test 3.

No code was copied from either project; the Swift is written for this app. If any is ever ported, its licence
notice goes with it.
