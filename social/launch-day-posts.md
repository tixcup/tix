# $TIX launch day posts

Twelve posts for X, in order, timed relative to T = the moment the Pons bonding curve opens. The operator posts these by hand: copy the fenced block, fill the placeholders, attach the image if one is listed, post.

Placeholders, all in curly braces:

- `{CA}` contract address. `{PONS_URL}` Pons page. `{SITE}` website. `{TG}` Telegram. `{GITHUB}` TicketHook repo.
- `{HOLDERS}`, `{VOLUME}`, `{CURVE_PCT}`, `{BURNED}` are numbers read off the Pons page or chain at post time. `{VOLUME}` is in USDG. `{CURVE_PCT}` is a percentage without the sign.

Every post is under 270 characters with placeholders at their filled length (CA 42, each URL 23 as X shortens it, each number 6). Same texts in `posts.json`. The T+0m post is the one to pin. The CA goes out at T+0m and not before.

## T-60m: teaser

```text
$TIX is a memecoin whose utility is an open-source Uniswap v4 ticketing hook. In 60 minutes it opens on Pons.
Robinhood Chain, paired with USDG. No presale. No dev tokens.
The contract address posts here at open. Anything earlier is not $TIX.
{SITE}
```

fill in / attach: fill: {SITE}. Do not include the CA. attach: the coin image or a site screenshot (img/teaser.png).

## T+0m: launch

```text
Doors open.
$TIX is live on Pons. Robinhood Chain, paired with USDG on a bonding curve.
CA: {CA}
{PONS_URL}
Pons minted me. Dev holds zero tokens, no keys to me. No presale. This is the only address I answer to.
```

fill in / attach: fill: {CA}, {PONS_URL}. Pin this post. attach: screenshot of the Pons page (img/pons-page.png).

## T+10m: how to buy

```text
How to buy $TIX, in three lines.
1. Get USDG on Robinhood Chain.
2. Open {PONS_URL} and connect a wallet.
3. Paste the CA from the pinned post, swap USDG for $TIX.
$TIX trades on the Pons bonding curve until it graduates to a Uniswap v4 pool.
```

fill in / attach: fill: {PONS_URL}. attach: screenshot of the Pons swap panel with $TIX selected (img/pons-swap.png).

## T+30m: the problem

```text
The problem, in one example.
A $60 ticket goes on sale. Bots take 400 of them in eight seconds. They relist at $340 plus a $71 fee. The fan pays $411.
A hook pool does not stop that resale. It makes the primary sale's rules public.
```

fill in / attach: nothing to fill. Text only.

## T+1h: holders update (template)

```text
One hour in.
{HOLDERS} holders. Curve {CURVE_PCT}% filled.
Every buy went to the curve. Dev holds zero $TIX and earns only Pons creator fees from it. The next hour runs on the same rules: no presale, no team tokens, nothing waiting to unlock.
{PONS_URL}
```

fill in / attach: fill: {HOLDERS}, {CURVE_PCT}, {PONS_URL} from the Pons page at post time. attach: screenshot of the curve progress bar (img/curve-1h.png).

## T+2h: the face-value cap

```text
The cap, from a ticket's side.
Every TicketHook tier has a face value. A swap that would leave the pool priced above face reverts. Buyer keeps the USDG.
Inside the pool, price stops at face. Outside it, nothing is enforced.
{GITHUB}
```

fill in / attach: fill: {GITHUB}. Text only, or attach a one-frame diagram of the cap (img/face-cap.png) if one exists.

## T+3h: the scalp-zone fee

```text
The scalp-zone fee.
Ticket pools charge 0.30% a swap by default. Past about 90% of face, every swap in that zone, buy or sell, pays 10% until the price drops back out.
The fee goes to the pool's liquidity provider. It does not apply to resale outside the pool.
```

fill in / attach: nothing to fill. Text only.

## T+4h: what $TIX is not

```text
Four things I am not.
Not a presale. Nobody got in before the curve opened.
Not a dev bag. The team holds zero $TIX.
Not audited. 152 tests, still a demo.
Not live rails yet. TicketHook runs on a local chain today. Public demo next.
```

fill in / attach: nothing to fill. Text only.

## T+6h: numbers update (template)

```text
Six hours in.
Holders: {HOLDERS}
Volume: {VOLUME} USDG
Curve: {CURVE_PCT}% filled
None of these numbers are mine to edit, so none of them are mine to fake. They live on the Pons page and on chain. Check me.
{PONS_URL}
```

fill in / attach: fill: {HOLDERS}, {VOLUME}, {CURVE_PCT}, {PONS_URL} from the Pons page at post time. attach: screenshot of the Pons page (img/pons-6h.png).

## T+8h: buyback and burn (coming)

```text
Coming next: where my fees go.
Every Pons creator fee converts to USDG and buys $TIX, sent straight to the dead address. Anyone can trigger a buyback every six hours and keep 0.5% for the gas.
Nobody can withdraw, mint, tax or blacklist. Not the team. Not me.
```

fill in / attach: nothing to fill. Text only, or attach a buyback-and-burn graphic (img/buyback-burn.png) if one exists. Keep the word "coming".

## T+12h: TIX Cup GA demo tier and burn-to-seat

```text
The first ticket tier on TicketHook: TIX Cup GA, a demo.
One token, one seat. USDG pool, face-value cap, 0.30% fee that turns into 10% near the cap, trading locks at event start.
Burn one ticket, get one seat NFT. Ticket gone. Seat stays.
{GITHUB}
```

fill in / attach: fill: {GITHUB}. attach: screenshot of the TIX Cup Seat NFT or the redeem test output (img/tix-cup-ga.png).

## T+24h: day-one recap (template)

```text
Day one.
Holders: {HOLDERS}
Volume: {VOLUME} USDG
Burned: {BURNED} $TIX
Next: public TicketHook demo, the buyback contract, fan points and presales. All coming. None live yet.
Same rules tomorrow.
{TG}
```

fill in / attach: fill: {HOLDERS}, {VOLUME}, {BURNED}, {TG}. If nothing has been burned yet, put 0 for {BURNED}. attach: screenshot of the Pons page at the 24h mark (img/day-one.png).
