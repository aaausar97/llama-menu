# Optional foreground tailnet gateway

Not needed for local use or [SSH forwarding](../README.md#connect-an-agent-from-another-machine). Commands below use an installed `llama`; after a checkout build use `./llama` instead.

**Migrating from the draft GUI Tailnet feature?** The app does not remove old Serve routes or port reservations. Arrange cleanup separately and verify the route is gone and the reservation released before reusing the endpoint.

## Prerequisites

- `llama tailnet status` checks Tailscale without changing configuration or exposing a service. It uses the executable in `/Applications/Tailscale.app` first, then `/opt/homebrew/bin/tailscale` or `/usr/local/bin/tailscale`. It does not fall back if the selected executable fails. Validated IPs, MagicDNS and advertised HTTPS are not proof of reachability, firewall policy or certificate trust.
- Use a ready **CLI-owned loopback backend** launched with [Keychain authentication](guide.md#native-backend-authentication) and an existing Homebrew Caddy at `/opt/homebrew/bin/caddy` or `/usr/local/bin/caddy`. The gateway will not adopt a GUI-owned or external backend; it rechecks backend authentication and pins forwarding to the original child.
- Use a separate strong client password. Clients must use HTTP Basic (user `llama`) over **verified HTTPS on every route**, including `/health`, UI routes and `OPTIONS`. Native backend auth alone does not cover every route. Do not send credentials over remote plaintext HTTP or skip TLS verification.

From an interactive terminal, create a private bcrypt hash file (cost 10–16); use the path of your Caddy executable. Let Caddy prompt; don't pass the password in argv or use the backend key as the password.

```bash
(umask 077; /opt/homebrew/bin/caddy hash-password --algorithm bcrypt --bcrypt-cost 12 > "$HOME/llama-gateway.hash")
```

The helper passes Caddy's config through stdin, with no admin endpoint, access logs or configuration persistence. This does not protect against root or a compromised process running as your user.

## Preferred: operator-owned Tailscale Serve

Use only a node you administer exclusively, with MagicDNS and HTTPS already enabled and a completely empty Serve config. Choose an unused loopback port distinct from both the backend and HTTPS ports.

```bash
llama tailnet serve-check 443 19001
llama tailnet gateway-serve 443 19001 "$HOME/llama-gateway.hash"
```

In a second terminal on the node, run the exact foreground Serve command printed by the helper. It uses `--https=443` and `http://127.0.0.1:19001` in this example; don't substitute `localhost` or add a path. Do not use `--bg`, public ingress, or a reset/override. Cancel if Tailscale asks for consent or policy changes. The helper never edits Serve config. Forwarding starts only after it sees one exact foreground HTTPS root mapping. Serve terminates TLS; only the hop to the gateway is plaintext on the same Mac.

Stop foreground Serve with Ctrl-C **first**, verify `serve-check` reports an empty config, then stop the gateway if still running. Stop forwarding before stopping, restarting or rotating the backend. The helper cannot remove a stale mapping after a crash: **do not reuse the loopback gateway port until Serve is confirmed empty**. Read-only checks cannot reserve the mapping or prove who owns it; detected changes close the gate and forwarding leases expire if checks stop.

## Explicit alternative: direct HTTPS

Use only on a trusted, exclusively managed Mac without conflicting VPNs or administrators. Tailscale must report `TUN: true` and exactly one IPv4 and one IPv6 node address. Each must appear exactly once on the same active, running, non-loopback point-to-point `utun` interface with a nonzero index and no extra Tailscale node-range address. These snapshots do not prove interface ownership or reachability. Use Serve if the association cannot be verified.

Choose one numeric IP from `llama tailnet status` (no brackets in the argument). The gateway binds only that IP and interface. Supply a trusted PEM certificate (and chain) with that IP in the SAN and its PEM private key. The helper does not issue certificates, change trust stores or set tailnet policy.

```bash
llama tailnet gateway-direct "$TAILNET_IP" 8443 /absolute/path/cert.pem /absolute/path/key.pem "$HOME/llama-gateway.hash"
```

Use brackets in IPv6 URLs. Do not put another proxy or Serve route in front. Stop the gateway with Ctrl-C before stopping, restarting or rotating the backend.

## Copying and verifying the endpoint

Once forwarding is enabled, the app can offer the HTTPS URL for the matching read-only backend from a short-lived, credential-free local record. It does not manage the gateway or use that URL for probes, web chat or launch. Copy rechecks the listener and a unique valid record; a stale HTTPS copy action does not silently substitute loopback. This is not a reachability or TLS check.

Only test live forwarding on an isolated test node and tailnet. From an authorized peer, verify HTTPS and check that `/`, `/health`, `/v1/models` and `OPTIONS /health` deny missing or wrong credentials (401) before trying valid credentials (for example, `curl --user llama https://NODE/v1/models` prompts for the password). Confirm a denied peer cannot connect and forwarding ends on teardown or backend loss. The offline fixtures do not establish live reachability.
