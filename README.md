# dev-agent-setup

Turns a fresh Ubuntu 24.04 server into a machine for one person's coding
agents (Claude Code, Codex, Pi), driven through Omnigent's web UI over
Tailscale.

## Why

An agent with a shell can use every credential on the machine it runs on.
Running it on a laptop puts the owner's SSH keys, browser sessions and cloud
logins within its reach. A dedicated server holds only the credentials issued
to the agent on purpose, so the server is the security boundary. The agent
user has passwordless `sudo`; if it breaks the server, rebuild it.

## Trust model

- The agent is root on its server. Anything on that server, including the
  human accounts on it, is the agent's.
- Keep personal credentials off the server: public SSH keys only, and never
  `ssh -A` into it. Root can use a forwarded agent wherever the key works.
- Whoever reaches the server's Omnigent UI controls the agent. The tailnet
  policy decides who that is.
- The server must not reach your other devices. The tailnet policy denies
  it; `verify-tailnet-isolation` proves the denial.
- Whoever administers the hosting account can read the server's disk,
  including the agent's logins.

## What is installed

| Tool | Installed via | Verification |
| --- | --- | --- |
| Docker Engine | download.docker.com apt repo, newest of docker-ce 29, containerd.io 2, compose 5; newest buildx | apt signature; repo key fingerprint pinned |
| gh | cli.github.com apt repo, latest | apt signature; repo key fingerprints pinned |
| Tailscale | pkgs.tailscale.com apt repo, newest 1.x | apt signature; repo key fingerprint pinned |
| Go | go.dev tarball, `/opt` | sha256 pinned |
| Node.js | nodejs.org tarball, `/opt` | sha256 pinned |
| git, jq, python3 | Ubuntu archive | apt signature |
| uv | GitHub release tarball, `~/.local/bin` | sha256 pinned |
| Claude Code | native binary, `~/.local/share/claude/versions` | GPG-signed manifest, key fingerprint pinned, sha256 pinned |
| Omnigent | `uv tool install` from PyPI | version pinned |
| Codex | `npm install -g` into `~/.local` | version pinned |
| Pi | pi.dev installer lockfile + `npm ci`, `~/.pi/agent/install` | version pinned; lockfile sha256 pinned |

Every version, checksum and key fingerprint lives in
[`versions.env`](versions.env). `provision.sh` refuses to run on anything but
amd64 Ubuntu 24.04, because the pins and apt repositories are for that.

`omnigent.service` runs Omnigent as `agent`: its single-user server (web UI,
no login) on `127.0.0.1:6767` and the host daemon. A weekly
`docker-prune.timer` removes unused images and build cache older than 7 days
and fails if `/` stays above 85% full.

## Set up a server

### 1. Server

- Ubuntu 24.04, x86 (amd64).
- A provider firewall that allows only SSH inbound.
- No private networks shared with other machines, and no secrets in
  cloud-init user data: the agent can read the metadata service.
- SSH: keys only, no root login.

### 2. Provision

```sh
git clone --branch <release tag> https://github.com/erg-ai/dev-agent-setup
cd dev-agent-setup
sudo ./provision.sh versions.env
sudo -u agent -H bash -l ./check-versions.sh versions.env
```

`provision.sh` creates the `agent` user, installs
everything, and enables `omnigent.service`. It is idempotent.

### 3. Tailnet policy (once per tailnet)

In the Tailscale admin console:

1. **DNS:** enable MagicDNS, then HTTPS Certificates.
2. **Access controls:** every agent server carries `tag:agent` plus its
   owner's tag. For two people:

   ```json
   {
     "tagOwners": {
       "tag:agent": ["alice@github"],
       "tag:alice": ["alice@github"],
       "tag:bob": ["alice@github"]
     },
     "grants": [
       { "src": ["alice@github"], "dst": ["alice@github"], "ip": ["*"] },
       { "src": ["bob@github"], "dst": ["bob@github"], "ip": ["*"] },
       { "src": ["alice@github"], "dst": ["tag:alice"], "ip": ["tcp:443"] },
       { "src": ["bob@github"], "dst": ["tag:bob"], "ip": ["tcp:443"] }
     ],
     "tests": [
       {
         "src": "alice@github",
         "accept": ["tag:alice:443"],
         "deny": ["tag:bob:443", "tag:alice:22", "tag:alice:6767"]
       },
       {
         "src": "tag:agent",
         "deny": ["alice@github:22", "bob@github:22"]
       },
       {
         "src": "tag:alice",
         "deny": ["tag:bob:443"]
       }
     ]
   }
   ```

   - Tags add up, never intersect: a grant to `tag:alice` reaches every
     device carrying `tag:alice`. Put a person's tag only on their agent
     server; `tag:agent` reaches every agent server.
   - Who reaches which agent lives in the grants' `src` lists. To share
     Bob's agent with Alice, add her to the `tag:bob` grant.
   - No rule may have `tag:agent`, a person's tag, `*` or
     `autogroup:tagged` as `src`. Delete the default allow-all rule.
   - A tagged device has no user identity, so `alice@github` as `src` or
     `dst` never matches an agent server.
   - Tailscale refuses to save a policy whose `tests` fail. Add a test pair
     per person.
   - Never give an agent server the `funnel` node attribute.
3. **Settings, Keys:** for each server, an auth key that is single-use,
   not ephemeral, pre-approved, tagged `tag:agent` and the owner's tag, and
   short-lived (1 day).

### 4. Join the tailnet

On the server, without the key landing in shell history:

```sh
read -rs TS_KEY && printf '%s' "$TS_KEY" \
  | sudo tailscale up --auth-key=file:/dev/stdin --advertise-tags=tag:agent,tag:<owner> \
  && unset TS_KEY
sudo enable-remote
sudo verify-tailnet-isolation <tailnet IP of one of your devices> 22
```

`enable-remote` allows the node's MagicDNS origin in Omnigent
(`/etc/dev-agent/omnigent-remote.env`), restarts `omnigent.service`, and runs
`tailscale serve --https=443` in front of it, tailnet only. It stops with an
explanation if the node is untagged or the tailnet lacks MagicDNS or HTTPS
certificates.

`verify-tailnet-isolation` passes only on positive evidence that the policy
denied this server: the peer answers a disco ping (which bypasses the
policy), the TCP connect times out, and the peer reports "rejected due to
acl". Then it checks the UI answers at `https://<MagicDNS name>/`.

### 5. Logins

In the agent's Omnigent terminal, by its owner:

1. `claude`, with the owner's own subscription.
2. `codex login` and `pi`, if used.
3. GitHub, with a fine-grained PAT for the agent's own machine account:
   ```sh
   read -rs GH_PAT && printf '%s' "$GH_PAT" | gh auth login --with-token && unset GH_PAT
   gh auth setup-git
   git config --global user.name <machine account>
   git config --global user.email <id>+<machine account>@users.noreply.github.com
   ```

## Upgrade pins

Change the pin in `versions.env`, then on the server, from a checkout at the
new tag:

```sh
sudo ./provision.sh versions.env
sudo systemctl restart omnigent
```

The restart ends running agent sessions. Claude Code and Pi can update
themselves; re-running `provision.sh` puts back the pinned versions.

## Rebuild

Delete the old node in the Tailscale admin console first, so the new one
keeps the MagicDNS name. Rebuild the server, then repeat steps 2, 4 and 5.

## Tests

Each needs only Docker and runs in CI on every PR, on `main`, and every
Monday at 05:00 UTC, so a pin that vanishes upstream fails within a week.

- `ci/shellcheck`
- `ci/container-provision-test`: runs `provision.sh` twice in `ubuntu:24.04`
  and checks every version after each run; the second run must download
  nothing. `provision.sh` must refuse Ubuntu 22.04 and a non-amd64
  architecture. Pass a directory to keep the logs.
- `ci/negative-checksum-test`: a corrupted Node.js or Go sha256 must make
  provisioning fail with a checksum mismatch for that file.
- `ci/docker-prune-test`: under real systemd with its own Docker daemon, in
  both image stores, the prune removes only old unused images and old build
  cache, and the unit fails above the disk limit. Mutants that drop the age
  filter, prune volumes or use `docker system prune` must fail the same
  check.
