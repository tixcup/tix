# $TIX tokenomics

Three rules. Everything below explains them.

## The three rules

1. No team tokens and no presale.
2. Creator fees buy back and burn $TIX.
3. Holding $TIX earns fan points that unlock early access to ticket presales.

## Where fees go

$TIX is launched on Pons v3 against USDG. It trades in its own Uniswap v4 pool from the first block, with the whole 1,000,000,000 supply in a liquidity position that Pons locks permanently. The launch was made with no dev buy, no creator tax and Pons's own buyback switched off.

Every trade pays the Pons hook a 1% fee on the USDG side. Pons keeps 30% of that fee. The other 70% is the creator's share, and the creator fee recipient of $TIX is the PonsBurner contract below, not a wallet.

The burner does three things and nothing else:

1. It claims the USDG that Pons credits to it.
2. It buys $TIX with that USDG in the $TIX Pons pool.
3. It sends what it bought to `0x000...dEaD`.

Anyone can trigger a burn by calling `execute`. The caller keeps 0.5% of the USDG spent in that call, which pays for the gas and gives bots a reason to do it. Everything else the burner receives is spent on $TIX that is burned.

Burns are paced. One `execute` is allowed every 30 minutes, and each one spends at most the amount of USDG that moves the pool price by about 1% (with a floor of 1 USDG so dust still clears). A buy that small costs more in trading fees to sandwich than it could earn, so the burner has no price oracle and does not need one. If fees arrive faster than that, they wait in the burner and burn over the following calls.

The burner has no owner. No one can withdraw from it, point it at another pool, pause it or change where the fees go, the dev included.

## Fan points

Points measure holding: one point per whole $TIX held for one hour. They are not a token, cannot be transferred and have no price.

The meter reads your real wallet balance. Call `sync` to check in; anyone can sync any wallet. Coins you add count from your next sync onward. If your balance ever drops below your last check-in, from a sell or a transfer out, the meter reads zero, and the next sync makes the reset permanent.

Points unlock one thing: buying during a ticket presale on a TicketHook pool whose event was registered with a presale minimum.

Limits, stated plainly: a dip that is fully restored before anyone syncs the wallet goes unnoticed, and the same coins moved between wallets can accrue in more than one of them. The presale gate checks eligibility, not an allowance, so neither trick lets one wallet buy more than any single eligible wallet could.

## Presale access

The hook owner registers each event and sets its `presaleUntil` and `presaleMinPoints`; neither can change afterwards. Until that time, ticket buys on that pool must go through the official TicketRouter, and the buyer's wallet needs at least that many points. Sells are never gated. The router has no owner and holds nothing; it exists so the hook knows who is really buying.

## Trust assumptions

- Pons decides when fees move. Fees build up in the Pons hook and reach the burner only when Pons sweeps the pool, which only Pons's own operator can do. A pool with fees waiting is normal.
- Pons can reassign the fee recipient. One hour after any launch, the Pons protocol owner (a 2-of-3 multisig) can send that launch's creator fees to a different address. Rule 2 holds for as long as the recipient shown for $TIX is the burner address below. Anyone can read it on chain.
- The Pons factory is upgradeable behind an 8-hour delay. The $TIX pool stays on the hook it launched with.
- Because the burner has no owner, a bug in it cannot be patched. If it ever stopped working, fees would sit unclaimed rather than go anywhere else. It was tested against the live Pons contracts on a fork of the chain before launch; it has not been audited.
- Whoever calls `execute` picks the moment of the buy. The per-call cap is the limit on what that can cost.
- Fan points are a loyalty signal, not proof of continuous holding. See the limits above.
- The hook owner picks the points meter and the trusted router. That decides who may buy during a presale window; it moves no funds and cannot change a registered event.
- Ticket pools are separate from $TIX. The wallet that seeds a ticket pool earns its sale proceeds and LP fees. For the TIX Cup GA demo that is the deployer wallet, and the demo tickets are priced at 1 USDG. That income is not $TIX creator fees.
- None of this is audited.

## What the dev cannot do

- Withdraw, rescue, sweep, mint, tax, blacklist, pause or upgrade anything held by the burner, the points meter, the router or the hook. One thing to know: OrganizerLP lets its owner pull that owner's own ticket liquidity and fees. It holds nothing else.
- Redirect the creator fees. Only the current fee recipient can move them, the current recipient is the burner, and the burner has no function that does it.
- Turn on a creator tax. It was set to zero at launch and Pons fixes it there.
- Change a registered event. Its cap, sale window and presale terms are permanent.
- Touch the $TIX contract or its liquidity. Pons mints the token and locks the position; nobody on the team has keys to either.
- There is no dividend, lottery or lock.

## Addresses

Robinhood Chain, chain id 4663.

| Contract | Address |
|---|---|
| $TIX | `0xTIX_CONTRACT_ADDRESS_PLACEHOLDER` |
| PonsBurner (creator fee recipient) | `0xBUYBACK_BURNER_ADDRESS_PLACEHOLDER` |
| FanPoints | `0xFAN_POINTS_ADDRESS_PLACEHOLDER` |
| TicketRouter | `0xTICKET_ROUTER_ADDRESS_PLACEHOLDER` |
| TicketHook | `0xTICKET_HOOK_ADDRESS_PLACEHOLDER` |
| Pons v3 factory | `0x134216dE473810945cD63d6c874e7a5c42E64ced` |
| Uniswap v4 PoolManager | `0x8366a39cc670b4001a1121b8f6a443a643e40951` |
| USDG | `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |

The repo also contains an earlier Splitter and BuybackBurner design for plain Uniswap v4 pools. They are tested but not deployed and play no part in $TIX.
