# Audits

[Sigma Prime](https://sigmaprime.io) completed two security reviews of Earn in August 2026, and
every Earn finding is resolved. The finalized reports are confidential; Tempo shares them under NDA
(request them through security@tempo.xyz). 0xMacro reviewed the Veda shared-vault stack contracts
separately. Each report is authoritative for its own scope.

| Report                | Auditor     | Version | Date        |
| --------------------- | ----------- | ------- | ----------- |
| Zones & Earn Review   | Sigma Prime | 1.1     | August 2026 |
| PropAMM & Earn Review | Sigma Prime | 2.0     | August 2026 |

## Zones & Earn Review

The Earn scope was:

- `EarnVault` and `EarnFees` vault and fee accounting
- `ERC4626Engine`
- `SingleZoneEarnRouter`
- `EarnContributionController`

## PropAMM & Earn Review

The Earn scope was:

- `EarnMerkleRewardDistributor`
- `VedaEngine`, `VedaForwardingSolver`, and `VedaPeripheryRegistry`
- `EarnVault` asynchronous redemption integration

The review also covered the DirectPropAMM pool contract.

## Veda shared-vault stack review

0xMacro reviewed the [Veda shared-vault stack](../modules/veda-shared-stacks.md) contracts under
`src/earn/engines/veda/shared/` (report Veda-110) at commit
`eb0173b983031449fb99e5bcda12c4d7356149b6`:

- `VedaStackFactory` and its two deployers in `VedaStackDeployers`
- `VedaVaultRegistry`
- `VedaRoleGranter`
- `VedaForwarderSteward`

They deploy the `VedaEngine` and `VedaForwardingSolver` of the PropAMM & Earn review, unmodified.
Each of the report's five findings is fixed or acknowledged in the commits that follow the reviewed
one: the fixes changed `VedaStackFactory` and `VedaForwarderSteward`, and the module page states the
assumption behind each acknowledged finding.

## Scope

Each report covers its listed components at the version it reviewed. Changes made after a report's
review are not covered by it; `EarnVault`, `EarnFees`, `ERC4626Engine`, `SingleZoneEarnRouter`,
`EarnContributionController`, and `EarnMerkleRewardDistributor` have all changed since.

No report covers:

- `PropAMMEngine`, which is experimental;
- `EarnRewardsFactory`, `EarnFactory`, and `ERC4626EngineFactory`;
- the current Foundry deployment scripts and the profile lifecycle tooling;
- the oracle and rebalance controller used with a DirectPropAMM pool; and
- contracts under `src/demo/`, offchain services, or the external venue,
  Zone, token, oracle, and pool dependencies.

Before a release, review anything outside that coverage and record the review alongside the
deployment's operational evidence.

Veda's own BoringVault audits are published at
[docs.veda.tech](https://docs.veda.tech/security-and-risk-controls/audits).
