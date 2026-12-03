#!/usr/bin/env bash
# One-command launch steps for Robinhood Chain mainnet (chain 4663). Reads .env.
#   script/go-live.sh launch  THE ONE COMMAND: Pons launch + burner + fee handover + hook stack + site fill
#   script/go-live.sh summary print everything that is live
#   script/go-live.sh publish push the clean public copy (code + site) to the public GitHub account
#   script/go-live.sh check   read-only: wallet, gas, token, timestamps
#   script/go-live.sh hook    dry-run, then broadcast script/Deploy.s.sol (hook, demo event, router, fan points)
#   script/go-live.sh addrs   print deployed addresses from the last broadcast
#   script/go-live.sh fill    write the CA, links and deployed addresses into site/ and TOKENOMICS.md
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
ENV_FILE="${ENV_FILE:-./.env}"
[ -f "$ENV_FILE" ] || { echo "no $ENV_FILE"; exit 1; }
set -a; . "$ENV_FILE"; set +a
CHAIN=4663
RUN=broadcast/Deploy.s.sol/$CHAIN/run-latest.json

need() { eval "v=\${$1:-}"; [ -n "$v" ] || { echo "MISSING in .env: $1"; exit 1; }; }

check() {
  need RPC_URL; need PRIVATE_KEY; need POOL_MANAGER; need USDG; need TIX
  local id; id=$(cast chain-id --rpc-url "$RPC_URL")
  [ "$id" = "$CHAIN" ] || { echo "wrong chain: $id"; exit 1; }
  local who; who=$(cast wallet address --private-key "$PRIVATE_KEY")
  local wei; wei=$(cast balance "$who" --rpc-url "$RPC_URL")
  echo "deployer        : $who"
  echo "ETH balance     : $(cast from-wei "$wei")  (deploy needs about 0.001)"
  [ "$(cast code "$TIX" --rpc-url "$RPC_URL")" != "0x" ] || { echo "TIX has no code at $TIX"; exit 1; }
  echo "TIX             : $(cast call "$TIX" 'name()(string)' --rpc-url "$RPC_URL") / $(cast call "$TIX" 'symbol()(string)' --rpc-url "$RPC_URL") / decimals $(cast call "$TIX" 'decimals()(uint8)' --rpc-url "$RPC_URL")"
  echo "TIX supply      : $(cast call "$TIX" 'totalSupply()(uint256)' --rpc-url "$RPC_URL")"
  local now; now=$(cast block latest -f timestamp --rpc-url "$RPC_URL")
  [ "$SALE_OPEN" -gt "$now" ] || { echo "SALE_OPEN is in the past"; exit 1; }
  echo "presale opens   : $(date -u -r "$SALE_OPEN" '+%Y-%m-%d %H:%M UTC')"
  echo "public sale     : $(date -u -r "${PRESALE_UNTIL:-$SALE_OPEN}" '+%Y-%m-%d %H:%M UTC')"
  echo "trading closes  : $(date -u -r "$EVENT_START" '+%Y-%m-%d %H:%M UTC')"
  [ "$(python3 -c "print(1 if int('$wei') >= 10**15 else 0)")" = "1" ] || { echo "fund the deployer with at least 0.001 ETH"; exit 1; }
  echo "OK"
}

addrs() {
  [ -f "$RUN" ] || { echo "no broadcast record at $RUN"; exit 1; }
  python3 - "$RUN" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
seen = {}
for t in d["transactions"]:
    if t.get("transactionType") in ("CREATE", "CREATE2") and t.get("contractName"):
        seen[t["contractName"]] = t["contractAddress"]
    for a in t.get("additionalContracts", []):
        if a.get("contractName"):
            seen[a["contractName"]] = a["address"]
for k, v in seen.items():
    print(f"{k:14s} {v}")
PY
}

hook() {
  check
  echo "--- dry run"
  forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" | tail -45
  printf "Broadcast to mainnet? type yes: "; read -r ok
  [ "$ok" = "yes" ] || { echo "stopped"; exit 1; }
  forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --broadcast --slow
  addrs
}

fill() {
  need TIX; need SITE_URL; need PONS_URL
  python3 - "$RUN" <<'PY'
import json, os, re, sys
env = os.environ
run = sys.argv[1]
addr = {}
if os.path.exists(run):
    d = json.load(open(run))
    for t in d["transactions"]:
        if t.get("transactionType") in ("CREATE", "CREATE2") and t.get("contractName"):
            addr[t["contractName"]] = t["contractAddress"]
        for a in t.get("additionalContracts", []):
            if a.get("contractName"):
                addr[a["contractName"]] = a["address"]
tix = env["TIX"]
site = env["SITE_URL"].rstrip("/")

def js(v):
    return json.dumps(v)

p = "site/index.html"
s = open(p).read()
conf = {
    "ca": tix,
    "ponsUrl": env["PONS_URL"],
    "x": env.get("X_URL", ""),
    "tg": env.get("TG_URL", ""),
    "github": env.get("GITHUB_URL", ""),
    "chartEmbedUrl": env.get("CHART_EMBED_URL", ""),
    "chartUrl": env.get("CHART_URL", ""),
}
for k, v in conf.items():
    s, n = re.subn(r'(\n  %s: )"[^"\n]*",' % re.escape(k), lambda m: m.group(1) + js(v) + ",", s, count=1)
    assert n == 1, k
s = re.sub(r'(<meta (?:property="og:image"|name="twitter:image") content=")[^"]*(")', lambda m: m.group(1) + site + "/og.png" + m.group(2), s)
open(p, "w").write(s)

p = "TOKENOMICS.md"
s = open(p).read()
rows = {
    "0xTIX_CONTRACT_ADDRESS_PLACEHOLDER": tix,
    "0xFAN_POINTS_ADDRESS_PLACEHOLDER": addr.get("FanPoints"),
    "0xTICKET_ROUTER_ADDRESS_PLACEHOLDER": addr.get("TicketRouter"),
    "0xTICKET_HOOK_ADDRESS_PLACEHOLDER": addr.get("TicketHook"),
    "0xSPLITTER_ADDRESS_PLACEHOLDER": env.get("SPLITTER_ADDRESS") or None,
    "0xBUYBACK_BURNER_ADDRESS_PLACEHOLDER": env.get("BURNER_ADDRESS") or None,
}
for k, v in rows.items():
    if v:
        s = s.replace(k, v)
open(p, "w").write(s)

p = "site/tokenomics.json"
s = open(p).read().replace("0xTIX_CONTRACT_ADDRESS_PLACEHOLDER", tix)
open(p, "w").write(s)
left = [l for f in ("site/index.html", "TOKENOMICS.md", "site/tokenomics.json") for l in open(f).read().split("\n") if "PLACEHOLDER" in l and "checklist" not in l.lower()]
print("filled. placeholders still open:", len(left))
for l in left:
    print("  ", l.strip()[:120])
PY
}

# Writes KEY=VALUE into the env file, replacing an existing line or appending.
setenv() {
  python3 - "$ENV_FILE" "$1" "$2" <<'PY'
import re, sys
path, key, val = sys.argv[1:4]
s = open(path).read()
line = key + "=" + val
if re.search(r"(?m)^" + re.escape(key) + r"=.*$", s):
    s = re.sub(r"(?m)^" + re.escape(key) + r"=.*$", lambda m: line, s, count=1)
else:
    s = s.rstrip("\n") + "\n" + line + "\n"
open(path, "w").write(s)
PY
}

prelaunch() {
  need RPC_URL; need PRIVATE_KEY; need POOL_MANAGER; need USDG
  need TOKEN_NAME; need TOKEN_SYMBOL; need TOKEN_LOGO
  local id; id=$(cast chain-id --rpc-url "$RPC_URL")
  [ "$id" = "$CHAIN" ] || { echo "wrong chain: $id"; exit 1; }
  local who; who=$(cast wallet address --private-key "$PRIVATE_KEY")
  local wei; wei=$(cast balance "$who" --rpc-url "$RPC_URL")
  echo "deploy wallet   : $who"
  echo "ETH balance     : $(cast from-wei "$wei")"
  # A fresh wallet needs the full budget; one that is mid-launch only needs gas to finish.
  local floor="3 * 10**15"
  [ "$(cast nonce "$who" --rpc-url "$RPC_URL")" = "0" ] || floor="2 * 10**14"
  [ "$(python3 -c "print(1 if int('$wei') >= $floor else 0)")" = "1" ] || {
    echo "NOT FUNDED YET: send at least 0.003 ETH (0.005 is comfortable) on Robinhood Chain to $who"; exit 1; }
}

# True when the last hook deployment record points at a contract that exists on the target chain.
hook_live() {
  [ -f "$RUN" ] || return 1
  local h; h=$(python3 -c "
import json
d = json.load(open('$RUN'))
print(next((t['contractAddress'] for t in d['transactions'] if t.get('contractName') == 'TicketHook'), ''))")
  [ -n "$h" ] || return 1
  [ "$(cast code "$h" --rpc-url "$RPC_URL")" != "0x" ]
}

# One command for the whole launch. Safe to run again: finished steps are skipped.
launch() {
  local LRUN=broadcast/Launch.s.sol/$CHAIN/run-latest.json
  prelaunch
  echo "This takes two to three minutes. Each step prints when it finishes, so quiet stretches are normal."
  if [ -z "${TIX:-}" ]; then
    echo "=== 1/4 launching $TOKEN_SYMBOL on Pons, deploying the burner, handing it the creator fees"
    local who nonce
    who=$(cast wallet address --private-key "$PRIVATE_KEY")
    nonce=$(cast nonce "$who" --rpc-url "$RPC_URL")
    if [ "$nonce" = "0" ]; then
      forge script script/Launch.s.sol:Launch --rpc-url "$RPC_URL" --broadcast --slow --gas-estimate-multiplier 200 | tail -25
    elif [ -f "$LRUN" ]; then
      # A previous run stopped part-way. Finish that same launch; never start a second one.
      echo "resuming the interrupted launch (wallet nonce $nonce)"
      forge script script/Launch.s.sol:Launch --rpc-url "$RPC_URL" --broadcast --slow --resume | tail -25
    else
      echo "STOP: this wallet has already sent $nonce transaction(s) but no launch record exists here."
      echo "Do not run this again. A launch may already be on chain; it needs a manual look."
      exit 1
    fi
    [ -f "$LRUN" ] || { echo "launch did not produce a broadcast record"; exit 1; }
    TIX=$(python3 -c "import json;print(json.load(open('$LRUN'))['returns']['token']['value'])")
    BURNER_ADDRESS=$(python3 -c "import json;print(json.load(open('$LRUN'))['returns']['burner']['value'])")
    [ "$(cast code "$TIX" --rpc-url "$RPC_URL")" != "0x" ] || { echo "token has no code on chain; launch failed"; exit 1; }
    setenv TIX "$TIX"; setenv BURNER_ADDRESS "$BURNER_ADDRESS"
    setenv PONS_URL "https://ponsfamily.com/launchpad/$(echo "$TIX" | tr 'A-F' 'a-f')"
    export TIX BURNER_ADDRESS
    PONS_URL="https://ponsfamily.com/launchpad/$(echo "$TIX" | tr 'A-F' 'a-f')"; export PONS_URL
  else
    echo "=== 1/4 token already launched: $TIX (skipping)"
  fi
  if ! hook_live; then
    echo "=== 2/4 deploying the ticket hook, demo event, router and fan points"
    if [ -f "$RUN" ]; then
      echo "resuming the interrupted hook deployment"
      forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --broadcast --slow --resume | tail -45
    else
      forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL" --broadcast --slow --gas-estimate-multiplier 200 | tail -45
    fi
  else
    echo "=== 2/4 hook stack already deployed (skipping)"
  fi
  echo "=== 3/4 writing addresses into the site and docs"
  if [ -n "${SITE_URL:-}" ]; then fill; else echo "SITE_URL not set yet; run 'script/go-live.sh fill' once it is"; fi
  if [ -n "${PUBLIC_GH_USER:-}" ] && [ -n "${SITE_URL:-}" ]; then
    echo "=== publishing the site and code"
    publish || echo "publish failed; the launch itself is done. Run 'script/go-live.sh publish' again later."
  fi
  echo "=== 4/4 summary"
  summary
}

summary() {
  echo "token (CA)      : ${TIX:-not launched}"
  echo "Pons page       : ${PONS_URL:-}"
  echo "burner          : ${BURNER_ADDRESS:-}"
  if hook_live; then addrs; fi
  if [ -n "${TIX:-}" ]; then
    local who; who=$(cast wallet address --private-key "$PRIVATE_KEY")
    echo "deploy wallet TIX balance: $(cast call "$TIX" 'balanceOf(address)(uint256)' "$who" --rpc-url "$RPC_URL")"
  fi
}

# Pushes a clean one-commit copy of the repo to the public account: code to <user>/tix, site/ to <user>.github.io.
# Uses that account's GitHub CLI login; the token is never printed and your default gh account is left alone.
publish() {
  need PUBLIC_GH_USER
  local gh; gh=$(command -v gh || echo "$HOME/.local/bin/gh")
  if [ -n "$(git status --porcelain)" ]; then
    git add -A
    git commit -q -m "Record launch addresses in site and docs"
  fi
  local tmp; tmp=$(mktemp -d)
  script/export-public.sh "$tmp/tix-public" >/dev/null
  local token auth
  token=$("$gh" auth token -h github.com -u "$PUBLIC_GH_USER")
  [ -n "$token" ] || { echo "no GitHub CLI login for $PUBLIC_GH_USER"; exit 1; }
  auth=$(printf "x-access-token:%s" "$token" | base64 | tr -d '\n')
  git -C "$tmp/tix-public" -c credential.helper= -c http.extraheader="AUTHORIZATION: basic $auth" \
    push -q --force "https://github.com/$PUBLIC_GH_USER/tix.git" main
  git -C "$tmp/tix-public" -c credential.helper= -c http.extraheader="AUTHORIZATION: basic $auth" \
    push -q --force "https://github.com/$PUBLIC_GH_USER/$PUBLIC_GH_USER.github.io.git" gh-pages:main
  echo "published code : https://github.com/$PUBLIC_GH_USER/tix"
  echo "published site : https://$PUBLIC_GH_USER.github.io (GitHub takes about a minute to refresh it)"
}

case "${1:-}" in
  check) check ;;
  hook) hook ;;
  addrs) addrs ;;
  fill) fill ;;
  launch) launch ;;
  summary) summary ;;
  publish) publish ;;
  *) sed -n 2,10p "$0" ;;
esac
