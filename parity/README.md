# ARC-AGI-3 Parity

Scripts for the [Harbor `arc-agi-3` adapter](https://github.com/harbor-framework/adapters/pull/35) parity experiments.

## Reproduction Steps

1. Clone arc-agi-3-benchmarking/adapter and export API keys:
```bash
git clone https://github.com/nullcolonelkernel/arc-agi-3-benchmarking.git
git clone -b arc-agi-3-adapter https://github.com/harbor-framework/adapters.git

printf 'BASETEN_API_KEY=...\nARC_API_KEY=...\n' > arc-agi-3-benchmarking/.env
printf 'BASETEN_API_KEY=...\n' > adapters/.env
```

2. Run both sides:
```bash
cd arc-agi-3-benchmarking
bash parity/run_parity.sh
```

3. Score:
```bash
python3 parity/score_parity.py ../arc-agi-3-parity-out --json results.json
```

## Notes

- `run_parity.sh` generates the parity dataset, then runs the 5 games in this order: run 1 original, run 1 Harbor, run 2 original, run 2 Harbor. Results are written to `../arc-agi-3-parity-out`.
- Both sides use the `deepseek-v4-1-flash-low-provider-adapter-parity` config. The original side runs upstream `main.py` in competition mode. The Harbor side runs `harbor run` with `arc_agi_3_agent:ArcAgi3Agent`.
- A game that ends from a provider or infrastructure error (no `WIN`, `GAME_OVER`, `TIMEOUT` or `MAX_ACTIONS` outcome) is rerun up to 3 times. Invalid attempts are kept as `*.invalid-aN`.
- `score_parity.py` takes the original-side score from upstream's scorecard in `logs.log` and the Harbor-side score from the verifier reward * 100, then reports per-run mean RHAE, mean ± sample SEM, and run range overlap.
