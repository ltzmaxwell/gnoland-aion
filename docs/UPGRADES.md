# Upgrades

## Operator steps: schedule, halt, restart

1. **Schedule** (the genesis `upgrade_authority` only). Genesis params set it:

   ```toml
   [upgrade]
   authority = "g1..."
   ```

   Then sign and broadcast `MsgScheduleUpgrade` for height `U` and rules version `v`:

   ```sh
   gnokey maketx schedule-upgrade --key <name> --remote <host:rpc_port> --broadcast <chain_id> <U> <v>
   ```

   (Dev chains may pass a dev secret instead of `--key`: `... --broadcast <secret> <chain_id> <U> <v>`.)

   Any other signer is refused with `signer <addr> is not the upgrade_authority`. At the end of
   block `U` every binary writes `rules_version = v` into chain state.

2. **Halt**. Restart the node with `--halt-height H` (an operator setting, never stored in a
   snapshot). At height `H` (live, or while replaying stored blocks at start; `H+1` is never
   applied) the node writes `snapshots/H.snap`, logs
   `[halt] reached halt height H`, and exits 0. This holds even with `--snapshot-interval 0`; if
   H.snap cannot be written (or a validator update is pending at H) it exits 1 and says why. Halt heights are listed in `snapshots/halts`;
   retention never deletes those snapshots.

3. **Restart** with the new binary on the same `--data-dir`. It loads the newest snapshot,
   migrates its format if older (log: `migrated ... from format 2 to 4` or `from format 3 to 4`), and checks the state's
   `rules_version` (the params-store value, not the snapshot header) against its supported
   range. Outside it, it exits non-zero with
   `state rules_version r is outside this binary's supported range MIN..MAX`.

A binary that reaches an upgrade whose `rules_version` is above its `MAX_RULES` commits block
`U`, writes no snapshot at `U`, logs
`upgrade to rules_version v at height U needs a newer binary (this one supports up to MAX)`,
and exits 1 before block `U+1`. The same stop happens when it replays stored blocks or syncs
past `U`: block `U+1` is refused. Start the newer binary on the same home; state is identical.

A home whose `blocks.wal` does not hold one line per stored block, in order (written by an older binary, where `broadcast_tx_commit` blocks got no line, or cut, emptied or deleted), is refused at start with `blocks.wal line k holds height h, want k ...` or `blocks.wal has no line for height k ...`, both ending `resync this data dir from an empty one`: start from an empty `--data-dir` and let it sync.

## Snapshot format and code-as-data

Node snapshot format 3 added the writer's `rules_version` range (`1..1` filled on format 2->3).
Node snapshot format 4 pairs with app snapshot format 2, adding `BcFunc.compile_rules` (the
`rules_version` that compiled each function) and `GnoMachine.rules_version`. Format 2 and 3
files load through migrations that fill `compile_rules = 1` on every saved function and set each
machine's `rules_version` from the state's `upgrade/rules_version` param. A snapshot whose header
`rules_version` differs from its state, or whose outer and inner format versions do not match, is
refused naming both.

Compiled VM code is stored as data in snapshots and never recompiled on load (D11). That means:

- Every later change to AST nodes, `BcInstr`, `BcFunc`, or `GnoType` requires a snapshot format
  bump with a migration that fills defaults for older saved code.
- Every compiler behaviour change (such as `rules_version >= 2` emitting `BC_ADD_CONST` for
  `expr + int_literal`) must be gated by `rules_version` just like gas constants, so a node
  replaying from genesis compiles pre-upgrade deploys under the old rules and matches a
  snapshot-loaded node on app hash, function numbers, bytecode lengths, and gas.

## Checks

- `scripts/verify_upgrade_schedule.sh` verifies format-2 (`01e6352`) migration, `gnokey`
  scheduling, halt-height snapshots, and `MIN_RULES`/`MAX_RULES` refusals.
- `scripts/verify_upgrade_height.sh` verifies an end-to-end upgrade across height `U = 15`
  from a real format-3 binary (`88f2926`, `MAX_RULES = 1`) to the current binary (format 4,
  `v1 + v2` gas and compiler rules), including post-`U` snapshot restart, genesis-replay twin
  parity, full-node fast-sync across `U`, and `MIN_RULES = 2` refusal.
