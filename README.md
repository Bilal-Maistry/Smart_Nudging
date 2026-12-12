# Smart\_Nudging: Closed-Loop Nudge Optimisation

Software prototype for the paper *"A Closed-Loop Machine Learning Framework for Dynamic Choice Architecture: Self-Correcting Nudges to Reduce Carbon Footprint and Plate Waste in Institutional Dining."*

**All results produced by this prototype are simulated, not real-world findings.**

## Current status: M0 complete

M0 fixes the shared definitions every later milestone builds on:

|Path|What it is|
|-|-|
|`config/experiment\_config.v1.json`|Every numeric setting (λ, β, thresholds, windows, seeds). Immutable once used; changes create v2.|
|`contracts/feature\_schema.v1.json`|The 16-dimensional φ in fixed order (10 context + 6 action features), with definitions of D and M.|
|`contracts/schemas/`|JSON Schemas for the config and the five service endpoints.|
|`contracts/samples/`|One worked example per endpoint (plus a rollback case and both reference-fit outcomes).|
|`tools/validate\_contracts.py`|Schema validation plus cross-field rules a schema can't express.|
|`python/tests/test\_contracts.py`|24 tests, including 20 that feed deliberately broken payloads and check they're rejected.|

## Setup

Requires Python 3.10+.

```bash
cd sustainable-dining
python -m venv .venv
source .venv/bin/activate          # Windows: .venv\\Scripts\\activate
pip install -r python/requirements.txt
```

## Verify

```bash
python tools/validate\_contracts.py                     # should end with "All contracts valid."
python -m unittest discover -s python/tests -v         # should report 24 tests, OK
```

## Repository layout

```
config/            experiment configuration (single source of truth for parameters)
contracts/         feature schema, JSON Schemas, sample payloads
tools/             contract validator
python/
  core/            M1: policies, dedup, D/M, context, reference, reward, safety, learners (pure, no I/O)
  simulator/       M2: synthetic mess and scenarios (ground truth lives here only)
  eval\_harness/    M3: batch evaluation of all strategies
  ml\_service/      M5: FastAPI wrapper over core; must never import simulator
  tests/
backend/           M6: Java 17 / Spring Boot / PostgreSQL (only writer to the database)
frontend/          M8: React dashboard
```

## Conventions fixed in M0

* **Layout hash:** `sha256(",".join(ordering))`, where `ordering` lists eligible menu-item ids from most to least visible slot. Two policies with the same hash are the same layout.
* **D** = −Σ (vᵢᵃ − vᵢ⁰)·cᵢ and **M** = ½ Σ |vᵢᵃ − vᵢ⁰|, over eligible items. Both are exactly 0 for the P0 layout.
* **Units:** carbon in kg CO₂e, mass in grams; per-attendee metrics divide by **actual** attendance; context features use **expected** attendance only.
* **Per-dish waste** is `null` unless genuinely measured. It is never estimated from the mixed bin.
* **Simulator output** has exactly the shape of a manual observation (`additionalProperties: false`), so ground truth cannot cross into the app.
* **P0** can never be put in cooldown, and a P0-only deployment can raise an alert but never a rollback.

## Provisional values to sensitivity-test

These are engineering choices, not values from the paper: λ\_W = 1, β = 1, waste thresholds (3σ spike, 2σ/√3 sustained), uptake thresholds (20% / 10%), cooldown of 3 occurrences, exposure window of 9 meals, category shrinkage k = 2.

## Scenarios

Seven simulator scenarios: `NO\_PLACEMENT\_EFFECT`, `SUCCESSFUL\_NUDGING`, `FAILED\_SUBSTITUTION`, `NUDGE\_FATIGUE`, `CHANGING\_PREFERENCES`, `CONTEXT\_DEPENDENT` (the best policy differs by meal type), and `AVOIDANCE\_STRESS` (strong nudging reduces uptake).

## Next: M1

Implement `python/core` against these contracts, with unit tests for policy mapping, deduplication, D/M, reward monotonicity, rollback and cooldown semantics, and feature leakage.

