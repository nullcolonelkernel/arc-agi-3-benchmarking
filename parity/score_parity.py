"""
Score an ARC-AGI-3 parity output folder written by run_parity.sh.

Original side: Each game's score from upstream's own scorecard.
Harbor side: Each trial's verifier reward * 100.
Per run: Mean RHAE over the games. Reports mean +/- sample SEM per side and whether run ranges overlap.

Usage:
    python3 score_parity.py <out-dir> [--json results.json]
"""

from __future__ import annotations

import argparse
import json
import re
import statistics
import sys
from pathlib import Path


def original_score(game_dir: Path, game: str) -> float | None:
    """Return the game's score from the last scorecard JSON in logs.log."""
    log = game_dir / "logs.log"
    if not log.is_file():
        return None

    text = log.read_text(errors="replace")
    starts = [m.end() - 1 for m in re.finditer(r"\| INFO \| \{", text)]

    for start in reversed(starts):
        try:
            card, _ = json.JSONDecoder().raw_decode(text[start:])
        except json.JSONDecodeError:
            continue

        for env in card.get("environments", []):
            if env.get("id") == game:
                return float(env["score"])

    return None


def harbor_score(job_dir: Path) -> float | None:
    """Return the trial's verifier reward x 100."""
    rewards = list(job_dir.glob("*/verifier/reward.txt"))
    if len(rewards) != 1:
        return None

    return 100 * float(rewards[0].read_text().strip())


def summarize(runs: list[float]) -> str:
    if len(runs) < 2:
        return f"{runs[0]:.2f} (n=1)" if runs else "n/a"

    sem = statistics.stdev(runs) / len(runs) ** 0.5
    return f"{statistics.mean(runs):.2f} ± {sem:.2f}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out", type=Path)
    parser.add_argument("--json", type=Path, default=None)
    args = parser.parse_args()

    settings = (args.out / "provenance" / "settings.txt").read_text() if (args.out / "provenance" / "settings.txt").exists() else ""
    games_line = next((l for l in settings.splitlines() if l.startswith("games=")), "")
    games = games_line.removeprefix("games=").split()
    runs = sorted({p.name for side in ("original", "harbor") for p in (args.out / side).glob("run*") if p.is_dir()})

    if not games:
        games = sorted({p.name for p in (args.out / "original").glob("run*/*") if p.is_dir() and ".invalid" not in p.name})

    results: dict = {"games": games, "runs": runs, "per_game": {}, "per_run": {"original": [], "harbor": []}, "missing": []}

    for run in runs:
        run_scores = {"original": [], "harbor": []}

        for game in games:
            o_dir = args.out / "original" / run / game
            h_dir = args.out / "harbor" / run / game
            o = original_score(o_dir, game) if (o_dir / "VALID").exists() else None
            h = harbor_score(h_dir) if (h_dir / "VALID").exists() else None

            results["per_game"].setdefault(game, {"original": [], "harbor": []})
            for side, score in (("original", o), ("harbor", h)):
                results["per_game"][game][side].append(score)
                if score is None:
                    results["missing"].append(f"{side}/{run}/{game}")
                else:
                    run_scores[side].append(score)

        for side in ("original", "harbor"):
            # A run's mean is only comparable if every game has a valid score
            complete = len(run_scores[side]) == len(games)
            results["per_run"][side].append(statistics.mean(run_scores[side]) if complete else None)

    print(f"\nPer-game RHAE (0-100), runs {', '.join(runs)}")
    print(f"{'game':16} {'original':>24} {'harbor':>24}")
    for game, sides in results["per_game"].items():
        fmt = lambda xs: ", ".join("—" if x is None else f"{x:.2f}" for x in xs)
        print(f"{game:16} {fmt(sides['original']):>24} {fmt(sides['harbor']):>24}")

    print("\nPer-run mean RHAE over the games")
    complete = {}
    for side in ("original", "harbor"):
        vals = results["per_run"][side]
        complete[side] = [v for v in vals if v is not None]
        print(f"  {side:8}: runs={['—' if v is None else round(v, 2) for v in vals]}  mean ± SEM = {summarize(complete[side])}")

    o, h = complete["original"], complete["harbor"]
    if o and h:
        overlap = max(o) >= min(h) and max(h) >= min(o)
        results["ranges_overlap"] = overlap
        print(f"\nRun ranges: original [{min(o):.2f}, {max(o):.2f}], harbor [{min(h):.2f}, {max(h):.2f}] -> overlap: {'YES' if overlap else 'NO'}")

    if results["missing"]:
        print(f"\nMissing/invalid (excluded): {', '.join(results['missing'])}")

    invalid = sorted(str(p.relative_to(args.out)) for p in args.out.glob("*/run*/*.invalid-a*") if p.is_dir())
    results["invalid_attempts"] = invalid
    if invalid:
        print(f"Invalid attempts (rerun): {', '.join(invalid)}")

    if args.json:
        args.json.write_text(json.dumps(results, indent=2))
        print(f"\nWrote {args.json}")


if __name__ == "__main__":
    sys.exit(main())
