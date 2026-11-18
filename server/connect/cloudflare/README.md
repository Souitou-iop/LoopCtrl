# LoopCtrl relay behind Cloudflare Tunnel and Cloudflare Access

A third way to reach a phone from another network, beside the in-app relay
behind your own reverse proxy and a Tailscale/Headscale tailnet. It is the
**same relay** (`../relay/`): you swap the reverse proxy and open port for a
Cloudflare Tunnel, and let Cloudflare Access decide who may talk to it.

```
phone (LoopCtrl app) ──wss──┐
agent / script  ────https───┼─► Cloudflare edge ─► Access ─► cloudflared ─► relay ─► (tunnel to the phone)
person in a browser ────────┘     (TLS, DDoS)   service token | login     (no inbound port)
```

| | |
|---|---|
| Good for | A server with no public IP or open port, one TLS-and-DNS setup done in a dashboard, and an identity layer in front of the control page (SSO, email codes, device rules) for people. |
| Costs | A Cloudflare account and a domain on it (Zero Trust free plan is enough for a few users). Cloudflare sits in the path of the control page and the encrypted traffic; see *Trust*. |
| Not for | Heavy continuous screen streaming on a plain free plan (check Cloudflare's terms for video through the proxy). Prefer Tailscale or your own proxy for that. |

## Who authenticates how

Cloudflare Access is a gate in front of the relay. LoopCtrl's own checks stay on:
the phone still signs in to the relay with its device key, an operator still pairs
(X25519) with the phone, and every call is still sealed end to end.

| Client | Gets through Access with | Where |
|---|---|---|
| The phone (LoopCtrl app) | a **service token** | typed into *Add connection > Enter manually* (the secret is kept in the Keychain) |
| Agents, scripts, the CLI | a service token | `LOOPCTRL_RELAY_URL`, `CF_ACCESS_CLIENT_ID` and `CF_ACCESS_CLIENT_SECRET` in the Python client's environment |
| People, in a browser | Access login (SSO, one-time PIN, …) | the Access page, then the control page |

## 1. Prepare the relay

```sh
cd server/connect/cloudflare
cp relay.env.example relay.env && cp cloudflare.env.example cloudflare.env
chmod 600 relay.env cloudflare.env
$EDITOR relay.env                       # operator token, hostname
install -d -m 0700 -o 65532 -g 65532 state
```

Set `RELAY_VERSION` to a published image that includes Cloudflare support. To use
the relay from this checkout before that image is published, build it locally:

```sh
docker build -t ghcr.io/souitou-iop/loopctrl-relay:local ../relay
export RELAY_VERSION=local
```

## 2. Create the tunnel

Zero Trust dashboard > Networks > Tunnels > Create a tunnel (Cloudflared). Copy its
token into `cloudflare.env`. Configure Access in the next step before adding the
public hostname.

## 3. Protect it with Access

Zero Trust > Access > Applications > Add > Self-hosted, domain `relay.example.com`
(whole host, no path). Policies, in this order:

1. **Service Auth** (action *Service Auth*): include *Service Token* > the tokens below.
2. **People** (action *Allow*): include the emails or groups that may open the control page.

Create the tokens under Access > Service Auth > Service Tokens, one per phone and
one per operator or agent, so each can be revoked alone. Choose **Non-expiring** for
the phone's token: an expired token locks the phone out, and the app has no screen
to change a connection's token (rotating it means unbinding and enrolling again).
The secret is shown once; keep it in a password manager, never in a repository.

With Access in place, add the public hostname `relay.example.com` to the tunnel.
Set the service type to `HTTP` and the service URL to `relay:8787` (`127.0.0.1:8787`
if the relay runs on the host). For a locally managed tunnel, see
`config.example.yml`. Start the Compose services from this directory:

```sh
docker compose up -d
docker compose logs cloudflared | grep -i "registered tunnel connection"
```

## 4. Enrol a phone and drive it

From the repository root on the operator's machine, replace the placeholders with
the operator token from `relay.env` and the two service token values:

```sh
export LOOPCTRL_RELAY_URL=https://relay.example.com
export LOOPCTRL_RELAY_OPERATOR_TOKEN='replace-with-relay-operator-token'
export CF_ACCESS_CLIENT_ID='replace-with-operator-client-id'
export CF_ACCESS_CLIENT_SECRET='replace-with-operator-client-secret'
server/cli/loopctrl relay enroll --name "Alex"    # prints the loopctrl://connect link
```

The Python clients send Access headers only to the HTTPS origin configured in
`LOOPCTRL_RELAY_URL`. Serve phones under `/d/<slug>/` on the same hostname and port.

On the phone: LoopCtrl > Remote Service > Add connection. Paste or scan the invite
for the server and code, then, under **Enter Manually**, fill the *Cloudflare Access
client ID* and *secret* of the phone's service token before *Continue*. (A link may
also carry `&cf_id=…&cf_secret=…` for a private hand-over; a QR code on a screen
others can see should not.) Then, from an operator machine with the same two
variables set:

```sh
device_id='replace-with-device-id'
phone_url='https://relay.example.com/d/replace-with-device-slug/'
server/cli/loopctrl relay devices                  # each phone's public address
server/cli/loopctrl relay pair --device-id "$device_id"
server/cli/loopctrl relay call --device-id "$device_id" device_info
# or the phone's address directly:
python3 Scripts/loopctrl_rpc.py --host "$phone_url" call device_info
```

A person opens `https://relay.example.com/d/<slug>/remote`, signs in at Cloudflare,
and gets the control page. Agents never use that page: they use the CLI, MCP server
or Python client (the phone's `/skill`).

## Trust

Cloudflare terminates TLS in front of the relay, so it can see the control page and
the sealed envelopes the relay forwards. As with any relay, it cannot read or forge
a call (the envelope and pairing stay between operator and phone), but it could
serve a changed control page to a browser. Agents never load that page. The relay's
operator token still guards `/v1/admin` behind Access: two locks.

## Limits to know

- Behind Cloudflare the relay takes the client address from `CF-Connecting-IP`
  (only from the trusted proxy range in `relay.env`/compose), so rate limits and the
  address a phone shows for a browser are the real client's.
- A WebSocket idle for ~100 s is closed by Cloudflare; the app pings every 20 s.
- Service tokens expire as configured at creation; a 403 from the edge reads as
  "server unreachable" in the app.
- Not tested end to end in this repository's CI: it needs a Cloudflare account. The
  app, CLI and relay changes are covered by unit tests; run the steps above once on
  your account before relying on it.
