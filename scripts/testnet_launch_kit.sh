#!/usr/bin/env bash
# Turnkey Multi-Machine Testnet Launch Kit for gnoland-aion (P2b).
# Subcommands:
#   init-bundle       Generate isolated Validator + Remote Signer + Sentry + Seed + gnoweb + Monitoring bundles
#   assemble-genesis  Decentralized public-key-only genesis ceremony (operators never share private keys)
#   verify-bundle     Deep security, manifest, permission, key-isolation & cross-wiring audit
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOWEB="${AION_GNOWEB:-$ROOT/bin/gnoweb}"

exec python3 - "$ROOT" "$GNOLAND" "$GNOWEB" "$@" <<'PY'
import argparse
import hashlib
import ipaddress
import json
import os
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys

ROOT, GNOLAND, GNOWEB = sys.argv[1], sys.argv[2], sys.argv[3]
ARGV = sys.argv[4:]

SAFE_IDENT_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
SAFE_DOMAIN_RE = re.compile(r"^[A-Za-z0-9.-]{1,128}$")
SAFE_HOST_RE = re.compile(r"^[A-Za-z0-9.-]{1,128}$")
SAFE_G1_RE = re.compile(r"^g1[a-z0-9]{38}$")
SAFE_RFC3339_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
SAFE_BAL_RE = re.compile(r"^g1[a-z0-9]{38}=[0-9]+ugnot$")
SAFE_VAL_SPEC_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}=[A-Za-z0-9+/=]{40,64}:[1-9][0-9]*$")


def fail(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def validate_ident(name, val):
    if not SAFE_IDENT_RE.match(val):
        fail(f"invalid {name}: {val!r}")


def validate_host(name, val):
    if not SAFE_HOST_RE.match(val) or val.startswith("-") or ".." in val:
        fail(f"invalid {name}: {val!r}")


ALLOWED_SIGNER_NETS = [
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),
]


def validate_signer_private_ip(host, mode="multi-host"):
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        fail(f"signer host must be an explicit private IPv4 address (not hostname/DNS): {host!r}")
    if ip.version != 4:
        fail(f"signer host must be IPv4: {host!r}")
    if ip.is_unspecified or str(ip) == "0.0.0.0":
        fail(f"signer host must NEVER be 0.0.0.0: {host!r}")
    if str(ip) == "100.100.100.200":
        fail(f"signer host must NEVER be cloud metadata IP {host!r}")
    if mode == "local-rehearsal" and str(ip) == "127.0.0.1":
        return
    if not any(ip in net for net in ALLOWED_SIGNER_NETS):
        fail(
            f"signer host {host!r} is outside allowed private ranges "
            "(10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10); "
            "loopback 127.0.0.1 is allowed only in local-rehearsal mode"
        )


def check_not_in_git_repo(out_dir):
    parent = os.path.abspath(out_dir)
    cur = parent
    while True:
        if os.path.exists(os.path.join(cur, ".git")):
            fail(f"--out {out_dir!r} is inside a git repository ({cur}); refuse to generate key bundles inside git")
        nxt = os.path.dirname(cur)
        if nxt == cur:
            break
        cur = nxt


def run_cmd(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        fail(f"command failed ({p.returncode}): {' '.join(cmd)}\nstdout: {p.stdout}\nstderr: {p.stderr}")
    return p.stdout


def parse_kv(text):
    out = {}
    for tok in text.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def write_text(path, content, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(path, mode)


def alloc_free_ports(count):
    socks = []
    ports = []
    try:
        for _ in range(count):
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(("127.0.0.1", 0))
            ports.append(s.getsockname()[1])
            socks.append(s)
    finally:
        for s in socks:
            s.close()
    return ports


def cmd_assemble_genesis(args):
    if not os.path.isfile(GNOLAND) or not os.access(GNOLAND, os.X_OK):
        fail(f"gnoland binary not found or not executable: {GNOLAND}")
    validate_ident("chain-id", args.chain_id)
    if not SAFE_RFC3339_RE.match(args.genesis_time):
        fail(f"invalid --genesis-time (expected YYYY-MM-DDTHH:MM:SSZ): {args.genesis_time!r}")
    if len(args.validator) < 4:
        fail(f"assemble-genesis requires at least 4 validators for BFT fault tolerance (got {len(args.validator)})")
    if os.path.exists(args.out):
        fail(f"refusing to overwrite existing genesis file: {args.out}")
    seen_names, seen_pubs = set(), set()
    for v in args.validator:
        if not SAFE_VAL_SPEC_RE.match(v):
            fail(f"invalid --validator spec (expected moniker=pubkey_b64:power): {v!r}")
        nm, rest = v.split("=", 1)
        pub = rest.rsplit(":", 1)[0]
        if nm in seen_names or pub in seen_pubs:
            fail(f"duplicate validator moniker or pubkey: {v!r}")
        seen_names.add(nm)
        seen_pubs.add(pub)
    cmd = [
        GNOLAND, "genesis", "init",
        "--chain-id", args.chain_id,
        "--genesis-time", args.genesis_time,
        "--out", args.out,
        "--valset-timelock", str(args.valset_timelock),
        "--upgrade-min-lead", str(args.upgrade_min_lead),
    ]
    for v in args.validator:
        cmd.extend(["--validator", v])
    if args.gov_authority:
        if not SAFE_G1_RE.match(args.gov_authority):
            fail(f"invalid --gov-authority: {args.gov_authority!r}")
        cmd.extend(["--valset-authority", args.gov_authority])
        cmd.extend(["--param", f"upgrade/authority={args.gov_authority}"])
    for bal in args.balance:
        if not SAFE_BAL_RE.match(bal):
            fail(f"invalid --balance (expected g1...=<amt>ugnot): {bal!r}")
        cmd.extend(["--balance", bal])
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    run_cmd(cmd)
    os.chmod(args.out, 0o644)
    digest = sha256_file(args.out)
    write_text(args.out + ".sha256", f"{digest}  {os.path.basename(args.out)}\n", 0o644)
    print(f"ASSEMBLE_GENESIS_OK out={args.out} validators={len(args.validator)} sha256={digest}")


def cmd_init_bundle(args):
    if not os.path.isfile(GNOLAND) or not os.access(GNOLAND, os.X_OK):
        fail(f"gnoland binary not found or not executable: {GNOLAND}")
    validate_ident("chain-id", args.chain_id)
    if not SAFE_DOMAIN_RE.match(args.domain):
        fail(f"invalid --domain: {args.domain!r}")
    if not SAFE_RFC3339_RE.match(args.genesis_time):
        fail(f"invalid --genesis-time: {args.genesis_time!r}")
    if args.valset_timelock < 0 or args.upgrade_min_lead < 0:
        fail("timelock and min-lead must be non-negative integers")
    if args.block_ms < 50 or args.block_ms > 60000:
        fail("--block-ms out of range [50, 60000]")

    out_dir = os.path.abspath(args.out)
    check_not_in_git_repo(out_dir)
    if os.path.exists(out_dir) and os.listdir(out_dir):
        fail(
            f"refusing to overwrite non-empty directory {out_dir!r} "
            "(never overwrite priv_validator_state.json; choose a fresh --out and new --chain-id)"
        )

    mode = args.mode
    if mode == "multi-host":
        if not args.val_hosts or not args.signer_hosts or not args.sentry_hosts or not args.seed_hosts:
            fail("multi-host mode requires --val-hosts, --signer-hosts, --sentry-hosts, and --seed-hosts")
        val_hosts = [h.strip() for h in args.val_hosts.split(",") if h.strip()]
        signer_hosts = [h.strip() for h in args.signer_hosts.split(",") if h.strip()]
        sentry_hosts = [h.strip() for h in args.sentry_hosts.split(",") if h.strip()]
        seed_hosts = [h.strip() for h in args.seed_hosts.split(",") if h.strip()]
        if len(val_hosts) < 4:
            fail(f"multi-host requires >= 4 validators for BFT fault tolerance (got {len(val_hosts)})")
        if len(signer_hosts) != len(val_hosts):
            fail(f"--signer-hosts count ({len(signer_hosts)}) must match --val-hosts count ({len(val_hosts)})")
        if len(sentry_hosts) < 2:
            fail(f"multi-host requires >= 2 sentries to eliminate single point of failure (got {len(sentry_hosts)})")
        if len(seed_hosts) < 1:
            fail("multi-host requires >= 1 seed host")
        for h in val_hosts:
            validate_host("val-host", h)
        for h in signer_hosts:
            validate_signer_private_ip(h, "multi-host")
        for h in sentry_hosts:
            validate_host("sentry-host", h)
        for h in seed_hosts:
            validate_host("seed-host", h)
        if not args.gov_authority:
            fail("multi-host mode requires --gov-authority <g1...> (use an offline M-of-N multisig address)")
        if not SAFE_G1_RE.match(args.gov_authority):
            fail(f"invalid --gov-authority: {args.gov_authority!r}")
        val_count = len(val_hosts)
        sentry_count = len(sentry_hosts)
        seed_count = len(seed_hosts)
        valset_tl = args.valset_timelock if args.valset_timelock_set else 100
        upgrade_ml = args.upgrade_min_lead if args.upgrade_min_lead_set else 1000
    else:
        val_count = args.validators
        sentry_count = args.sentries
        seed_count = args.seeds
        if val_count < 4:
            fail(f"local-rehearsal requires >= 4 validators for BFT fault tolerance (got {val_count})")
        if sentry_count < 2:
            fail(f"local-rehearsal requires >= 2 sentries (got {sentry_count})")
        if seed_count < 1:
            fail("local-rehearsal requires >= 1 seed")
        if args.gov_authority and not SAFE_G1_RE.match(args.gov_authority):
            fail(f"invalid --gov-authority: {args.gov_authority!r}")
        val_hosts = ["127.0.0.1"] * val_count
        signer_hosts = ["127.0.0.1"] * val_count
        sentry_hosts = ["127.0.0.1"] * sentry_count
        seed_hosts = ["127.0.0.1"] * seed_count
        valset_tl = args.valset_timelock
        upgrade_ml = args.upgrade_min_lead

    for bal in args.balance:
        if not SAFE_BAL_RE.match(bal):
            fail(f"invalid --balance (expected g1...=<amt>ugnot): {bal!r}")

    os.makedirs(out_dir, mode=0o700, exist_ok=True)
    for sub in ("shared", "signers", "validators", "sentries", "seeds", "explorer/gnoweb"):
        os.makedirs(os.path.join(out_dir, sub), mode=0o700, exist_ok=True)
    os.chmod(os.path.join(out_dir, "shared"), 0o755)
    os.chmod(os.path.join(out_dir, "explorer"), 0o755)
    os.chmod(os.path.join(out_dir, "explorer/gnoweb"), 0o755)

    # Allocate ports: multi-host uses standard Tendermint2 ports per host; local-rehearsal allocates unique localhost ports.
    if mode == "multi-host":
        val_p2p = [26656] * val_count
        val_rpc = [26657] * val_count
        signer_ports = [26659] * val_count
        sentry_p2p = [26656] * sentry_count
        sentry_rpc = [26657] * sentry_count
        seed_p2p = [26656] * seed_count
        seed_rpc = [26657] * seed_count
        web_port = 8888
    else:
        total_ports = val_count * 3 + sentry_count * 2 + seed_count * 2 + 1
        ps = alloc_free_ports(total_ports)
        idx = 0
        val_p2p = ps[idx:idx + val_count]; idx += val_count
        val_rpc = ps[idx:idx + val_count]; idx += val_count
        signer_ports = ps[idx:idx + val_count]; idx += val_count
        sentry_p2p = ps[idx:idx + sentry_count]; idx += sentry_count
        sentry_rpc = ps[idx:idx + sentry_count]; idx += sentry_count
        seed_p2p = ps[idx:idx + seed_count]; idx += seed_count
        seed_rpc = ps[idx:idx + seed_count]; idx += seed_count
        web_port = ps[idx]

    # 1. Initialize isolated remote signers + validator P2P node keys (NEVER leave priv_validator_key in validator homes!)
    signers_info = []
    vals_info = []
    for i in range(val_count):
        s_home = os.path.join(out_dir, "signers", f"signer{i}")
        s_out = run_cmd([GNOLAND, "signer", "init", "--home", s_home])
        skv = parse_kv(s_out)
        if not skv.get("signer_node_id") or not skv.get("pubkey_b64") or not skv.get("validator_address"):
            fail(f"signer{i} init output missing required fields: {s_out}")
        signers_info.append({
            "index": i, "home": s_home, "host": signer_hosts[i], "port": signer_ports[i],
            "signer_node_id": skv["signer_node_id"], "pubkey_b64": skv["pubkey_b64"],
            "validator_address": skv["validator_address"],
        })

        v_home = os.path.join(out_dir, "validators", f"val{i}")
        v_sec = os.path.join(v_home, "secrets")
        run_cmd([GNOLAND, "secrets", "init", "--data-dir", v_sec])
        vkv = parse_kv(run_cmd([GNOLAND, "secrets", "show", "--data-dir", v_sec]))
        # Delete local priv_validator_key.json completely; validator MUST sign exclusively via remote signer!
        pvk = os.path.join(v_sec, "priv_validator_key.json")
        if os.path.exists(pvk):
            os.unlink(pvk)
        os.chmod(v_sec, 0o700)
        os.chmod(os.path.join(v_sec, "node_key.json"), 0o600)
        vals_info.append({
            "index": i, "home": v_home, "host": val_hosts[i],
            "p2p_port": val_p2p[i], "rpc_port": val_rpc[i],
            "node_id": vkv["node_id"],
        })

    # 2. Initialize sentries & seeds (node_key.json ONLY; delete priv_validator_key.json!)
    sentries_info = []
    for j in range(sentry_count):
        sn_home = os.path.join(out_dir, "sentries", f"sentry{j}")
        sn_sec = os.path.join(sn_home, "secrets")
        run_cmd([GNOLAND, "secrets", "init", "--data-dir", sn_sec])
        snkv = parse_kv(run_cmd([GNOLAND, "secrets", "show", "--data-dir", sn_sec]))
        pvk = os.path.join(sn_sec, "priv_validator_key.json")
        if os.path.exists(pvk):
            os.unlink(pvk)
        os.chmod(sn_sec, 0o700)
        os.chmod(os.path.join(sn_sec, "node_key.json"), 0o600)
        sentries_info.append({
            "index": j, "home": sn_home, "host": sentry_hosts[j],
            "p2p_port": sentry_p2p[j], "rpc_port": sentry_rpc[j],
            "node_id": snkv["node_id"],
        })

    seeds_info = []
    for k in range(seed_count):
        sd_home = os.path.join(out_dir, "seeds", f"seed{k}")
        sd_sec = os.path.join(sd_home, "secrets")
        run_cmd([GNOLAND, "secrets", "init", "--data-dir", sd_sec])
        sdkv = parse_kv(run_cmd([GNOLAND, "secrets", "show", "--data-dir", sd_sec]))
        pvk = os.path.join(sd_sec, "priv_validator_key.json")
        if os.path.exists(pvk):
            os.unlink(pvk)
        os.chmod(sd_sec, 0o700)
        os.chmod(os.path.join(sd_sec, "node_key.json"), 0o600)
        seeds_info.append({
            "index": k, "home": sd_home, "host": seed_hosts[k],
            "p2p_port": seed_p2p[k], "rpc_port": seed_rpc[k],
            "node_id": sdkv["node_id"],
        })

    # 3. Generate shared/genesis.json
    genesis_path = os.path.join(out_dir, "shared", "genesis.json")
    gcmd = [
        GNOLAND, "genesis", "init",
        "--chain-id", args.chain_id,
        "--genesis-time", args.genesis_time,
        "--out", genesis_path,
        "--valset-timelock", str(valset_tl),
        "--upgrade-min-lead", str(upgrade_ml),
    ]
    for i in range(val_count):
        gcmd.extend(["--validator", f"val{i}={signers_info[i]['pubkey_b64']}:10"])
    if args.gov_authority:
        gcmd.extend(["--valset-authority", args.gov_authority])
        gcmd.extend(["--param", f"upgrade/authority={args.gov_authority}"])
    for bal in args.balance:
        gcmd.extend(["--balance", bal])
    run_cmd(gcmd)
    os.chmod(genesis_path, 0o644)

    # 4. Copy public monitoring & proxy templates into shared/ (0644 non-secret)
    for fname in ("alerts.yml", "grafana-dashboard.json", "nginx-rpc.conf", "caddy-rpc.Caddyfile"):
        dst = os.path.join(out_dir, "shared", fname)
        shutil.copyfile(os.path.join(ROOT, "deploy", fname), dst)
        os.chmod(dst, 0o644)

    # Generate tailored shared/prometheus.yml scraping private RPC endpoints (localhost/VPN only!)
    prom_targets = []
    for v in vals_info:
        prom_targets.append(f"          - 127.0.0.1:{v['rpc_port']} # val{v['index']} (scrape locally or over private VPN)")
    for s in sentries_info:
        prom_targets.append(f"          - 127.0.0.1:{s['rpc_port']} # sentry{s['index']}")
    prom_yml = (
        "global:\n"
        "  scrape_interval: 15s\n"
        "  evaluation_interval: 15s\n\n"
        "rule_files:\n"
        "  - alerts.yml\n\n"
        "scrape_configs:\n"
        "  - job_name: gnoland\n"
        "    metrics_path: /metrics\n"
        "    static_configs:\n"
        "      - targets:\n" + "\n".join(prom_targets) + "\n"
        "        labels:\n"
        f"          chain_id: {args.chain_id}\n"
    )
    write_text(os.path.join(out_dir, "shared", "prometheus.yml"), prom_yml, 0o644)

    # 5. Generate shared/peers.json — STRICTLY public seeds & sentries ONLY (ZERO validator IDs or IPs!)
    public_peers = {
        "chain_id": args.chain_id,
        "domain": args.domain,
        "mode": mode,
        "seeds": [
            {"moniker": f"seed{s['index']}", "node_id": s["node_id"], "p2p": f"{s['node_id']}@{s['host']}:{s['p2p_port']}"}
            for s in seeds_info
        ],
        "sentries": [
            {"moniker": f"sentry{s['index']}", "node_id": s["node_id"], "p2p": f"{s['node_id']}@{s['host']}:{s['p2p_port']}", "rpc_port": s["rpc_port"]}
            for s in sentries_info
        ],
        "explorer": {"gnoweb_port": web_port, "upstream_sentry": "sentry0"},
    }
    write_text(os.path.join(out_dir, "shared", "peers.json"), json.dumps(public_peers, indent=2) + "\n", 0o644)

    # 6. Helper to write executable `exec` start.sh & hardened systemd unit for each role
    all_val_nids_csv = ",".join(v["node_id"] for v in vals_info)
    snap_int = 1000 if mode == "multi-host" else 20
    retain_blks = 50000 if mode == "multi-host" else 5000
    bin_gnoland = "/usr/local/bin/gnoland" if mode == "multi-host" else GNOLAND
    bin_gnoweb = "/usr/local/bin/gnoweb" if mode == "multi-host" else GNOWEB

    # Signers
    for i, si in enumerate(signers_info):
        vi = vals_info[i]
        listen_addr = f"{si['host']}:{si['port']}"
        script = (
            "#!/usr/bin/env bash\nset -euo pipefail\numask 077\n"
            f"GNOLAND_BIN=\"${{GNOLAND_BIN:-{shlex.quote(bin_gnoland)}}}\"\n"
            f"HOME_DIR=\"${{HOME_DIR:-{shlex.quote(si['home'])}}}\"\n"
            "exec \"$GNOLAND_BIN\" signer start \\\n"
            "  --home \"$HOME_DIR\" \\\n"
            f"  --listen {shlex.quote(listen_addr)} \\\n"
            f"  --chain-id {shlex.quote(args.chain_id)} \\\n"
            f"  --allow-peer {shlex.quote(vi['node_id'])}\n"
        )
        write_text(os.path.join(si["home"], "start.sh"), script, 0o700)
        unit = (
            f"[Unit]\nDescription=gnoland-aion Remote Signer signer{i} ({args.chain_id})\n"
            "After=network-online.target\nWants=network-online.target\n\n"
            "[Service]\nType=simple\nUser=gnoland-signer\nGroup=gnoland-signer\nUMask=0077\n"
            f"WorkingDirectory=/var/lib/gnoland-signer-{i}\n"
            f"ExecStart=/usr/local/bin/gnoland signer start --home /var/lib/gnoland-signer-{i} "
            f"--listen {listen_addr} --chain-id {args.chain_id} --allow-peer {vi['node_id']}\n"
            "Restart=on-failure\nRestartSec=3s\nRestartPreventExitStatus=75\n"
            "LimitNOFILE=4096\nLimitCORE=0\nNoNewPrivileges=true\nProtectSystem=strict\n"
            f"ProtectHome=true\nPrivateTmp=true\nReadWritePaths=/var/lib/gnoland-signer-{i}\n\n"
            "[Install]\nWantedBy=multi-user.target\n"
        )
        write_text(os.path.join(si["home"], f"gnoland-signer-{i}.service"), unit, 0o644)

    # Validators (--pex=false, NO --seeds, NO public --external-addr, localhost RPC only, --remote-signer!)
    for i, vi in enumerate(vals_info):
        si = signers_info[i]
        # Connect to fellow private validators + all sentries
        v_peers = [f"{o['node_id']}@{o['host']}:{o['p2p_port']}" for o in vals_info if o["index"] != i]
        v_peers += [f"{s['node_id']}@{s['host']}:{s['p2p_port']}" for s in sentries_info]
        peers_csv = ",".join(v_peers)
        p2p_laddr = f"{vi['host']}:{vi['p2p_port']}"
        rpc_laddr = f"127.0.0.1:{vi['rpc_port']}"
        rs_spec = f"{si['signer_node_id']}@{si['host']}:{si['port']}"
        script = (
            "#!/usr/bin/env bash\nset -euo pipefail\numask 077\n"
            f"GNOLAND_BIN=\"${{GNOLAND_BIN:-{shlex.quote(bin_gnoland)}}}\"\n"
            f"HOME_DIR=\"${{HOME_DIR:-{shlex.quote(vi['home'])}}}\"\n"
            f"GENESIS_FILE=\"${{GENESIS_FILE:-{shlex.quote(genesis_path)}}}\"\n"
            "exec \"$GNOLAND_BIN\" node \\\n"
            "  --home \"$HOME_DIR\" \\\n"
            "  --genesis \"$GENESIS_FILE\" \\\n"
            f"  --moniker val{i} \\\n"
            f"  --p2p-laddr {shlex.quote(p2p_laddr)} \\\n"
            f"  --rpc-laddr {shlex.quote(rpc_laddr)} \\\n"
            f"  --remote-signer {shlex.quote(rs_spec)} \\\n"
            "  --pex=false \\\n"
            f"  --peers {shlex.quote(peers_csv)} \\\n"
            f"  --block-ms {args.block_ms} \\\n"
            f"  --snapshot-interval {snap_int} \\\n"
            "  --snapshot-keep-recent 3 \\\n"
            f"  --retain-blocks {retain_blks}\n"
        )
        write_text(os.path.join(vi["home"], "start.sh"), script, 0o700)
        unit = (
            f"[Unit]\nDescription=gnoland-aion Validator val{i} ({args.chain_id})\n"
            "After=network-online.target\nWants=network-online.target\n\n"
            "[Service]\nType=simple\nUser=gnoland\nGroup=gnoland\nUMask=0077\n"
            f"WorkingDirectory=/var/lib/gnoland-val-{i}\n"
            f"ExecStart=/usr/local/bin/gnoland node --home /var/lib/gnoland-val-{i} "
            f"--genesis /var/lib/gnoland-val-{i}/genesis.json --moniker val{i} "
            f"--p2p-laddr {p2p_laddr} --rpc-laddr {rpc_laddr} "
            f"--remote-signer {rs_spec} --pex=false --peers {peers_csv} "
            f"--block-ms {args.block_ms} --snapshot-interval {snap_int} "
            f"--snapshot-keep-recent 3 --retain-blocks {retain_blks}\n"
            "Restart=on-failure\nRestartSec=5s\nRestartPreventExitStatus=75\n"
            "LimitNOFILE=65536\nLimitCORE=0\nNoNewPrivileges=true\nProtectSystem=strict\n"
            f"ProtectHome=true\nPrivateTmp=true\nReadWritePaths=/var/lib/gnoland-val-{i}\n\n"
            "[Install]\nWantedBy=multi-user.target\n"
        )
        write_text(os.path.join(vi["home"], f"gnoland-val-{i}.service"), unit, 0o644)

    # Sentries (--full-node, --private-peer-ids <ALL_VAL_NIDS>, --pex=true, connects validators + peer sentries + seeds)
    for j, sn in enumerate(sentries_info):
        s_peers = [f"{v['node_id']}@{v['host']}:{v['p2p_port']}" for v in vals_info]
        s_peers += [f"{o['node_id']}@{o['host']}:{o['p2p_port']}" for o in sentries_info if o["index"] != j]
        s_peers += [f"{sd['node_id']}@{sd['host']}:{sd['p2p_port']}" for sd in seeds_info]
        peers_csv = ",".join(s_peers)
        p2p_laddr = f"{sn['host']}:{sn['p2p_port']}"
        rpc_laddr = f"127.0.0.1:{sn['rpc_port']}"
        ext_flag = f"  --external-addr {shlex.quote(p2p_laddr)} \\\n" if mode == "multi-host" else ""
        ext_unit = f" --external-addr {p2p_laddr}" if mode == "multi-host" else ""
        script = (
            "#!/usr/bin/env bash\nset -euo pipefail\numask 077\n"
            f"GNOLAND_BIN=\"${{GNOLAND_BIN:-{shlex.quote(bin_gnoland)}}}\"\n"
            f"HOME_DIR=\"${{HOME_DIR:-{shlex.quote(sn['home'])}}}\"\n"
            f"GENESIS_FILE=\"${{GENESIS_FILE:-{shlex.quote(genesis_path)}}}\"\n"
            "exec \"$GNOLAND_BIN\" node \\\n"
            "  --home \"$HOME_DIR\" \\\n"
            "  --genesis \"$GENESIS_FILE\" \\\n"
            f"  --moniker sentry{j} \\\n"
            "  --full-node \\\n"
            f"  --p2p-laddr {shlex.quote(p2p_laddr)} \\\n"
            f"{ext_flag}"
            f"  --rpc-laddr {shlex.quote(rpc_laddr)} \\\n"
            "  --pex=true \\\n"
            f"  --private-peer-ids {shlex.quote(all_val_nids_csv)} \\\n"
            f"  --peers {shlex.quote(peers_csv)} \\\n"
            f"  --block-ms {args.block_ms} \\\n"
            f"  --snapshot-interval {snap_int} \\\n"
            "  --snapshot-keep-recent 3 \\\n"
            f"  --retain-blocks {retain_blks}\n"
        )
        write_text(os.path.join(sn["home"], "start.sh"), script, 0o700)
        unit = (
            f"[Unit]\nDescription=gnoland-aion Sentry sentry{j} ({args.chain_id})\n"
            "After=network-online.target\nWants=network-online.target\n\n"
            "[Service]\nType=simple\nUser=gnoland\nGroup=gnoland\nUMask=0077\n"
            f"WorkingDirectory=/var/lib/gnoland-sentry-{j}\n"
            f"ExecStart=/usr/local/bin/gnoland node --home /var/lib/gnoland-sentry-{j} "
            f"--genesis /var/lib/gnoland-sentry-{j}/genesis.json --moniker sentry{j} --full-node "
            f"--p2p-laddr {p2p_laddr}{ext_unit} --rpc-laddr {rpc_laddr} --pex=true "
            f"--private-peer-ids {all_val_nids_csv} --peers {peers_csv} "
            f"--block-ms {args.block_ms} --snapshot-interval {snap_int} "
            f"--snapshot-keep-recent 3 --retain-blocks {retain_blks}\n"
            "Restart=on-failure\nRestartSec=5s\nRestartPreventExitStatus=75\n"
            "LimitNOFILE=65536\nLimitCORE=0\nNoNewPrivileges=true\nProtectSystem=strict\n"
            f"ProtectHome=true\nPrivateTmp=true\nReadWritePaths=/var/lib/gnoland-sentry-{j}\n\n"
            "[Install]\nWantedBy=multi-user.target\n"
        )
        write_text(os.path.join(sn["home"], f"gnoland-sentry-{j}.service"), unit, 0o644)

    # Seeds (--full-node, --pex=true, connects ONLY to sentries — NEVER directly to validators!)
    for k, sd in enumerate(seeds_info):
        sd_peers = [f"{s['node_id']}@{s['host']}:{s['p2p_port']}" for s in sentries_info]
        peers_csv = ",".join(sd_peers)
        p2p_laddr = f"{sd['host']}:{sd['p2p_port']}"
        rpc_laddr = f"127.0.0.1:{sd['rpc_port']}"
        ext_flag = f"  --external-addr {shlex.quote(p2p_laddr)} \\\n" if mode == "multi-host" else ""
        ext_unit = f" --external-addr {p2p_laddr}" if mode == "multi-host" else ""
        script = (
            "#!/usr/bin/env bash\nset -euo pipefail\numask 077\n"
            f"GNOLAND_BIN=\"${{GNOLAND_BIN:-{shlex.quote(bin_gnoland)}}}\"\n"
            f"HOME_DIR=\"${{HOME_DIR:-{shlex.quote(sd['home'])}}}\"\n"
            f"GENESIS_FILE=\"${{GENESIS_FILE:-{shlex.quote(genesis_path)}}}\"\n"
            "exec \"$GNOLAND_BIN\" node \\\n"
            "  --home \"$HOME_DIR\" \\\n"
            "  --genesis \"$GENESIS_FILE\" \\\n"
            f"  --moniker seed{k} \\\n"
            "  --full-node \\\n"
            f"  --p2p-laddr {shlex.quote(p2p_laddr)} \\\n"
            f"{ext_flag}"
            f"  --rpc-laddr {shlex.quote(rpc_laddr)} \\\n"
            "  --pex=true \\\n"
            f"  --peers {shlex.quote(peers_csv)} \\\n"
            f"  --block-ms {args.block_ms} \\\n"
            f"  --snapshot-interval {snap_int} \\\n"
            "  --snapshot-keep-recent 2 \\\n"
            f"  --retain-blocks {retain_blks}\n"
        )
        write_text(os.path.join(sd["home"], "start.sh"), script, 0o700)
        unit = (
            f"[Unit]\nDescription=gnoland-aion Seed seed{k} ({args.chain_id})\n"
            "After=network-online.target\nWants=network-online.target\n\n"
            "[Service]\nType=simple\nUser=gnoland\nGroup=gnoland\nUMask=0077\n"
            f"WorkingDirectory=/var/lib/gnoland-seed-{k}\n"
            f"ExecStart=/usr/local/bin/gnoland node --home /var/lib/gnoland-seed-{k} "
            f"--genesis /var/lib/gnoland-seed-{k}/genesis.json --moniker seed{k} --full-node "
            f"--p2p-laddr {p2p_laddr}{ext_unit} --rpc-laddr {rpc_laddr} --pex=true "
            f"--peers {peers_csv} --block-ms {args.block_ms} --snapshot-interval {snap_int} "
            f"--snapshot-keep-recent 2 --retain-blocks {retain_blks}\n"
            "Restart=on-failure\nRestartSec=5s\nRestartPreventExitStatus=75\n"
            "LimitNOFILE=65536\nLimitCORE=0\nNoNewPrivileges=true\nProtectSystem=strict\n"
            f"ProtectHome=true\nPrivateTmp=true\nReadWritePaths=/var/lib/gnoland-seed-{k}\n\n"
            "[Install]\nWantedBy=multi-user.target\n"
        )
        write_text(os.path.join(sd["home"], f"gnoland-seed-{k}.service"), unit, 0o644)

    # Explorer (gnoweb) — connects ONLY to sentry0 RPC (co-located on sentry0 host in multi-host), NO --dev-mode!
    web_remote = f"127.0.0.1:{sentries_info[0]['rpc_port']}"
    web_dir = os.path.join(out_dir, "explorer", "gnoweb")
    web_script = (
        "#!/usr/bin/env bash\nset -euo pipefail\numask 077\n"
        f"GNOWEB_BIN=\"${{GNOWEB_BIN:-{shlex.quote(bin_gnoweb)}}}\"\n"
        "exec \"$GNOWEB_BIN\" \\\n"
        f"  --port {web_port} \\\n"
        f"  --remote {shlex.quote(web_remote)} \\\n"
        f"  --chain-id {shlex.quote(args.chain_id)} \\\n"
        f"  --domain {shlex.quote(args.domain)}\n"
    )
    write_text(os.path.join(web_dir, "start.sh"), web_script, 0o755)
    web_unit = (
        f"[Unit]\nDescription=gnoland-aion gnoweb Explorer ({args.chain_id})\n"
        "After=network-online.target\nWants=network-online.target\n\n"
        "[Service]\nType=simple\nUser=gnoweb\nGroup=gnoweb\nUMask=0077\n"
        f"ExecStart=/usr/local/bin/gnoweb --port {web_port} --remote {web_remote} "
        f"--chain-id {args.chain_id} --domain {args.domain}\n"
        "Restart=on-failure\nRestartSec=3s\nLimitNOFILE=16384\nLimitCORE=0\n"
        "NoNewPrivileges=true\nProtectSystem=strict\nProtectHome=true\nPrivateTmp=true\n\n"
        "[Install]\nWantedBy=multi-user.target\n"
    )
    write_text(os.path.join(web_dir, "gnoweb.service"), web_unit, 0o644)

    # 7. Hardened staging docker-compose.yml (narrow per-service mounts, 127.0.0.1 bindings, mandatory Grafana password!)
    compose = (
        "# Staging / Observability docker-compose for gnoland-aion Launch Kit\n"
        "# Security: narrow read-only mounts, 127.0.0.1 bindings, explicit GRAFANA_ADMIN_PASSWORD required.\n"
        "services:\n"
        "  prometheus:\n"
        "    image: prom/prometheus:v2.53.0\n"
        "    restart: unless-stopped\n"
        "    ports:\n"
        "      - \"127.0.0.1:9090:9090\"\n"
        "    volumes:\n"
        "      - ./shared/prometheus.yml:/etc/prometheus/prometheus.yml:ro\n"
        "      - ./shared/alerts.yml:/etc/prometheus/alerts.yml:ro\n"
        "    command:\n"
        "      - --config.file=/etc/prometheus/prometheus.yml\n"
        "      - --web.listen-address=0.0.0.0:9090\n\n"
        "  grafana:\n"
        "    image: grafana/grafana:11.1.0\n"
        "    restart: unless-stopped\n"
        "    ports:\n"
        "      - \"127.0.0.1:3000:3000\"\n"
        "    environment:\n"
        "      - GF_SECURITY_ADMIN_USER=admin\n"
        "      - GF_SECURITY_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD:?set GRAFANA_ADMIN_PASSWORD}\n"
        "      - GF_USERS_ALLOW_SIGN_UP=false\n"
        "    volumes:\n"
        "      - ./shared/grafana-dashboard.json:/var/lib/grafana/dashboards/gnoland-aion.json:ro\n"
    )
    write_text(os.path.join(out_dir, "docker-compose.yml"), compose, 0o644)

    # 8. Write internal wiring metadata (OUTSIDE shared/ so validator IDs never enter shared/)
    topology = {
        "kit_marker": "gnoland-aion-launch-kit-v1",
        "chain_id": args.chain_id,
        "domain": args.domain,
        "mode": mode,
        "gov_authority": args.gov_authority or "",
        "valset_timelock": valset_tl,
        "upgrade_min_lead": upgrade_ml,
        "signers": [{k: v for k, v in s.items() if k != "home"} for s in signers_info],
        "validators": [{k: v for k, v in v.items() if k != "home"} for v in vals_info],
        "sentries": [{k: v for k, v in s.items() if k != "home"} for s in sentries_info],
        "seeds": [{k: v for k, v in s.items() if k != "home"} for s in seeds_info],
        "explorer": {"gnoweb_port": web_port, "upstream_rpc": web_remote},
    }
    write_text(os.path.join(out_dir, "topology.private.json"), json.dumps(topology, indent=2) + "\n", 0o600)

    # 9. Operator launch handoff checklist
    readme = f"""# gnoland-aion Testnet Launch Kit (`{args.chain_id}`)

- **Mode:** `{mode}`
- **Validators:** `{val_count}` (each backed by an isolated remote signer KMS — ZERO `priv_validator_key.json` in validator homes!)
- **Sentries:** `{sentry_count}` (each configured with `--private-peer-ids` hiding all `{val_count}` validators)
- **Seeds:** `{seed_count}` (peered ONLY with sentries — never validators)
- **Explorer:** `gnoweb` on port `{web_port}` pointed at `sentry0` RPC (`{web_remote}`), `--dev-mode` DISABLED
- **Governance:** authority=`{args.gov_authority or "(dev unset)"}`, `valset/timelock_blocks={valset_tl}`, `upgrade/min_lead_blocks={upgrade_ml}`

## Security & Distribution Checklist
1. **Verify before distributing:** run `scripts/testnet_launch_kit.sh verify-bundle <bundle_dir>` and compare `MANIFEST_ROOT_SHA256` out-of-band across operators.
2. **Never copy the entire bundle directory to any single host!** Copy ONLY each host's own directory plus `shared/genesis.json`:
   - Signer host `i` (`signers/signer<i>/`): keep `priv_validator_key.json` and `priv_validator_state.json` under OS user `gnoland-signer` (`0600`/`0700`); firewall port `{signer_ports[0]}` exclusively to validator `i`.
   - Validator host `i` (`validators/val<i>/` + `shared/genesis.json`): verify NO `priv_validator_key.json` exists; RPC stays bound to `127.0.0.1`.
   - Sentry host `j` (`sentries/sentry<j>/` + `shared/genesis.json` + `shared/nginx-rpc.conf`): front public RPC with `nginx-rpc.conf` or `caddy-rpc.Caddyfile` (blocks `/net_info`, `/metrics`, `/shutdown`, `/dump_consensus_state`).
   - Seed host `k` (`seeds/seed<k>/` + `shared/genesis.json`).
   - Explorer (`explorer/gnoweb/`): co-locate on `sentry0` host behind TLS reverse proxy.
3. **Monitoring:** run `GRAFANA_ADMIN_PASSWORD=<strong-pw> docker compose up -d` on a private monitoring host scraping `/metrics` over localhost or WireGuard VPN (never expose `/metrics` publicly).
"""
    write_text(os.path.join(out_dir, "README_LAUNCH.md"), readme, 0o644)

    # 10. Generate shared/manifest.sha256 covering EVERY non-secret public config, script, systemd unit, and compose file!
    manifest_files = []
    for rel in sorted([
        "shared/genesis.json",
        "shared/peers.json",
        "shared/alerts.yml",
        "shared/grafana-dashboard.json",
        "shared/prometheus.yml",
        "shared/nginx-rpc.conf",
        "shared/caddy-rpc.Caddyfile",
        "docker-compose.yml",
        "README_LAUNCH.md",
        "explorer/gnoweb/start.sh",
        "explorer/gnoweb/gnoweb.service",
    ]):
        manifest_files.append(rel)
    for i in range(val_count):
        manifest_files.append(f"signers/signer{i}/start.sh")
        manifest_files.append(f"signers/signer{i}/gnoland-signer-{i}.service")
        manifest_files.append(f"validators/val{i}/start.sh")
        manifest_files.append(f"validators/val{i}/gnoland-val-{i}.service")
    for j in range(sentry_count):
        manifest_files.append(f"sentries/sentry{j}/start.sh")
        manifest_files.append(f"sentries/sentry{j}/gnoland-sentry-{j}.service")
    for k in range(seed_count):
        manifest_files.append(f"seeds/seed{k}/start.sh")
        manifest_files.append(f"seeds/seed{k}/gnoland-seed-{k}.service")
    manifest_files.sort()
    lines = [f"{sha256_file(os.path.join(out_dir, rel))}  {rel}" for rel in manifest_files]
    manifest_path = os.path.join(out_dir, "shared", "manifest.sha256")
    write_text(manifest_path, "\n".join(lines) + "\n", 0o644)
    root_sha = sha256_file(manifest_path)

    print(
        f"LAUNCH_KIT_INIT_OK out={out_dir} mode={mode} chain_id={args.chain_id} "
        f"validators={val_count} sentries={sentry_count} seeds={seed_count} "
        f"MANIFEST_ROOT_SHA256={root_sha}"
    )


def cmd_verify_bundle(args):
    bdir = os.path.abspath(args.bundle_dir)
    if not os.path.isdir(bdir):
        fail(f"bundle directory not found: {bdir}")

    # 1. Verify manifest.sha256 integrity AND no unlisted files in shared/
    manifest_path = os.path.join(bdir, "shared", "manifest.sha256")
    if not os.path.isfile(manifest_path):
        fail("missing shared/manifest.sha256")
    listed = set()
    for ln in open(manifest_path, "r", encoding="utf-8"):
        ln = ln.strip()
        if not ln:
            continue
        parts = ln.split("  ", 1)
        if len(parts) != 2:
            fail(f"malformed manifest line: {ln!r}")
        want_sha, rel = parts
        if os.path.isabs(rel) or ".." in rel.split("/"):
            fail(f"unsafe manifest path: {rel!r}")
        full = os.path.join(bdir, rel)
        if not os.path.isfile(full) or os.path.islink(full):
            fail(f"manifest target missing or symlink: {rel}")
        got_sha = sha256_file(full)
        if got_sha != want_sha:
            fail(f"manifest checksum mismatch for {rel}: got={got_sha} want={want_sha}")
        listed.add(rel)

    shared_dir = os.path.join(bdir, "shared")
    for fn in os.listdir(shared_dir):
        if fn == "manifest.sha256":
            continue
        rel = f"shared/{fn}"
        if rel not in listed:
            fail(f"unlisted file in shared/: {rel}")

    # 2. Load genesis.json & topology.private.json & cross-check keys/wiring
    genesis = json.load(open(os.path.join(bdir, "shared", "genesis.json"), "r", encoding="utf-8"))
    topo = json.load(open(os.path.join(bdir, "topology.private.json"), "r", encoding="utf-8"))
    if topo.get("kit_marker") != "gnoland-aion-launch-kit-v1":
        fail("missing or invalid kit_marker in topology.private.json")

    chain_id = genesis.get("chain_id", "")
    if chain_id != topo.get("chain_id"):
        fail(f"chain_id mismatch: genesis={chain_id} topology={topo.get('chain_id')}")
    gen_vals = genesis.get("validators", [])
    if len(gen_vals) < 4 or len(gen_vals) != len(topo["validators"]) or len(gen_vals) != len(topo["signers"]):
        fail(f"validator count mismatch: genesis={len(gen_vals)} vals={len(topo['validators'])} signers={len(topo['signers'])}")

    gen_pubs = set()
    for gv in gen_vals:
        pk = gv.get("pub_key", {})
        val = pk.get("value", "") if isinstance(pk, dict) else ""
        if not val:
            fail(f"missing validator pub_key in genesis: {gv}")
        gen_pubs.add(val)

    seen_node_ids = set()
    seen_signer_ids = set()
    seen_pubs = set()
    val_nids = []
    val_hosts = set()

    for i, (v, s) in enumerate(zip(topo["validators"], topo["signers"])):
        vnid = v["node_id"]
        snid = s["signer_node_id"]
        spub = s["pubkey_b64"]
        if vnid in seen_node_ids or snid in seen_signer_ids or spub in seen_pubs:
            fail(f"duplicate node_id / signer_node_id / pubkey detected at val{i}")
        seen_node_ids.add(vnid)
        seen_signer_ids.add(snid)
        seen_pubs.add(spub)
        val_nids.append(vnid)
        if v["host"] != "127.0.0.1":
            val_hosts.add(v["host"])
        if spub not in gen_pubs:
            fail(f"signer{i} pubkey {spub} not present in shared/genesis.json")

        # Verify signer start.sh + unit match --allow-peer val{i} and --chain-id
        s_start = open(os.path.join(bdir, "signers", f"signer{i}", "start.sh"), "r", encoding="utf-8").read()
        s_unit = open(os.path.join(bdir, "signers", f"signer{i}", f"gnoland-signer-{i}.service"), "r", encoding="utf-8").read()
        for label, txt in ((f"signer{i}/start.sh", s_start), (f"signer{i}/unit", s_unit)):
            if f"--allow-peer {vnid}" not in txt:
                fail(f"{label} missing matching --allow-peer {vnid}")
            if f"--chain-id {chain_id}" not in txt:
                fail(f"{label} missing matching --chain-id {chain_id}")
        validate_signer_private_ip(s["host"], topo.get("mode", "multi-host"))

        # Verify validator start.sh + unit have --remote-signer signer{i}, --pex=false, NO --seeds, NO --external-addr
        v_start = open(os.path.join(bdir, "validators", f"val{i}", "start.sh"), "r", encoding="utf-8").read()
        v_unit = open(os.path.join(bdir, "validators", f"val{i}", f"gnoland-val-{i}.service"), "r", encoding="utf-8").read()
        want_rs = f"--remote-signer {snid}@{s['host']}:{s['port']}"
        for label, txt in ((f"val{i}/start.sh", v_start), (f"val{i}/unit", v_unit)):
            if want_rs not in txt:
                fail(f"{label} missing matching {want_rs}")
            if "--pex=false" not in txt:
                fail(f"{label} must disable PEX (--pex=false)")
            if "--seeds" in txt:
                fail(f"{label} must NOT set --seeds on a validator")
            if "--external-addr" in txt:
                fail(f"{label} must NOT advertise --external-addr on a validator")
            if "--rpc-laddr 127.0.0.1:" not in txt:
                fail(f"{label} must bind RPC strictly to 127.0.0.1")

    # 3. Verify every sentry hides ALL validator node IDs via --private-peer-ids
    for j, sn in enumerate(topo["sentries"]):
        if sn["node_id"] in seen_node_ids:
            fail(f"duplicate node_id on sentry{j}")
        seen_node_ids.add(sn["node_id"])
        for label, rel in (
            (f"sentry{j}/start.sh", f"sentries/sentry{j}/start.sh"),
            (f"sentry{j}/unit", f"sentries/sentry{j}/gnoland-sentry-{j}.service"),
        ):
            txt = open(os.path.join(bdir, rel), "r", encoding="utf-8").read()
            m = re.search(r"--private-peer-ids\s+([^\s\\]+)", txt)
            if not m:
                fail(f"{label} missing --private-peer-ids")
            hidden = set(m.group(1).strip("'\"").split(","))
            missing = set(val_nids) - hidden
            if missing:
                fail(f"{label} --private-peer-ids missing validators: {sorted(missing)}")

    # 4. Verify gnoweb never enables --dev-mode and connects to sentry0
    for rel in ("explorer/gnoweb/start.sh", "explorer/gnoweb/gnoweb.service"):
        txt = open(os.path.join(bdir, rel), "r", encoding="utf-8").read()
        if "--dev-mode" in txt:
            fail(f"{rel} must NEVER enable --dev-mode in production!")
        if f"--chain-id {chain_id}" not in txt:
            fail(f"{rel} missing matching --chain-id {chain_id}")

    # 5. Verify shared/ and seeds/ leak ZERO validator node IDs or validator private IPs
    for check_root in (os.path.join(bdir, "shared"), os.path.join(bdir, "seeds")):
        for r, _, files in os.walk(check_root):
            for fn in files:
                p = os.path.join(r, fn)
                raw = open(p, "r", encoding="utf-8", errors="ignore").read()
                for vnid in val_nids:
                    if vnid in raw:
                        fail(f"PRIVACY LEAK: validator node_id {vnid} leaked in {os.path.relpath(p, bdir)}")
                for vh in val_hosts:
                    if re.search(rf"(?<![0-9.]){re.escape(vh)}(?![0-9.])", raw):
                        fail(f"PRIVACY LEAK: validator host {vh} leaked in {os.path.relpath(p, bdir)}")

    # 6. Verify key isolation (no symlinks, no priv_validator_key outside signers/, no priv_key material leaked, strict 0600/0700 perms!)
    for r, dirs, files in os.walk(bdir):
        for name in dirs + files:
            p = os.path.join(r, name)
            if os.path.islink(p):
                fail(f"unexpected symlink in bundle: {os.path.relpath(p, bdir)}")
        for fn in files:
            p = os.path.join(r, fn)
            rel = os.path.relpath(p, bdir)
            if fn == "priv_validator_key.json":
                if not re.match(r"^signers/signer[0-9]+/secrets/priv_validator_key\.json$", rel):
                    fail(f"KEY ISOLATION VIOLATION: priv_validator_key.json found outside signers/: {rel}")
            if fn.endswith(".json") and not (
                re.match(r"^signers/signer[0-9]+/secrets/(priv_validator_key|signer_node_key)\.json$", rel)
                or re.match(r"^(validators/val|sentries/sentry|seeds/seed)[0-9]+/secrets/node_key\.json$", rel)
            ):
                raw = open(p, "r", encoding="utf-8", errors="ignore").read()
                if '"priv_key"' in raw:
                    fail(f"SECRET LEAK: private key material found in {rel}")
            if "/secrets/" in f"/{rel}":
                mode = stat.S_IMODE(os.stat(p).st_mode)
                if mode & 0o077:
                    fail(f"WEAK PERMS on secret file {rel}: {oct(mode)} (must be 0600)")
        for dn in dirs:
            p = os.path.join(r, dn)
            rel = os.path.relpath(p, bdir)
            if dn == "secrets":
                mode = stat.S_IMODE(os.stat(p).st_mode)
                if mode & 0o077:
                    fail(f"WEAK PERMS on secret dir {rel}: {oct(mode)} (must be 0700)")

    # 7. Verify proxy templates block /net_info and /metrics
    nginx_txt = open(os.path.join(bdir, "shared", "nginx-rpc.conf"), "r", encoding="utf-8").read()
    if "net_info" not in nginx_txt or "location = /metrics" not in nginx_txt:
        fail("shared/nginx-rpc.conf must block /net_info and /metrics")

    root_sha = sha256_file(manifest_path)
    print(f"VERIFY_BUNDLE_PASS dir={bdir} chain_id={chain_id} validators={len(val_nids)} MANIFEST_ROOT_SHA256={root_sha}")


def main():
    p = argparse.ArgumentParser(prog="testnet_launch_kit.sh")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_init = sub.add_parser("init-bundle")
    p_init.add_argument("--mode", choices=["local-rehearsal", "multi-host"], default="local-rehearsal")
    p_init.add_argument("--out", required=True)
    p_init.add_argument("--chain-id", required=True)
    p_init.add_argument("--domain", default="gno.land")
    p_init.add_argument("--genesis-time", default="2026-01-01T00:00:00Z")
    p_init.add_argument("--validators", type=int, default=4)
    p_init.add_argument("--sentries", type=int, default=2)
    p_init.add_argument("--seeds", type=int, default=1)
    p_init.add_argument("--val-hosts", default="")
    p_init.add_argument("--signer-hosts", default="")
    p_init.add_argument("--sentry-hosts", default="")
    p_init.add_argument("--seed-hosts", default="")
    p_init.add_argument("--gov-authority", default="")
    p_init.add_argument("--valset-timelock", type=int, default=None)
    p_init.add_argument("--upgrade-min-lead", type=int, default=None)
    p_init.add_argument("--block-ms", type=int, default=300)
    p_init.add_argument("--balance", action="append", default=[])

    p_asm = sub.add_parser("assemble-genesis")
    p_asm.add_argument("--chain-id", required=True)
    p_asm.add_argument("--genesis-time", default="2026-01-01T00:00:00Z")
    p_asm.add_argument("--out", required=True)
    p_asm.add_argument("--validator", action="append", required=True)
    p_asm.add_argument("--gov-authority", default="")
    p_asm.add_argument("--valset-timelock", type=int, default=100)
    p_asm.add_argument("--upgrade-min-lead", type=int, default=1000)
    p_asm.add_argument("--balance", action="append", default=[])

    p_ver = sub.add_parser("verify-bundle")
    p_ver.add_argument("bundle_dir")

    args = p.parse_args(ARGV)
    if args.cmd == "init-bundle":
        args.valset_timelock_set = args.valset_timelock is not None
        args.upgrade_min_lead_set = args.upgrade_min_lead is not None
        if args.valset_timelock is None:
            args.valset_timelock = 0
        if args.upgrade_min_lead is None:
            args.upgrade_min_lead = 0
        cmd_init_bundle(args)
    elif args.cmd == "assemble-genesis":
        cmd_assemble_genesis(args)
    elif args.cmd == "verify-bundle":
        cmd_verify_bundle(args)


if __name__ == "__main__":
    main()
PY
