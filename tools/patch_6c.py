"""M6c Python edits. Run from the project root:  .venv\Scripts\python tools\patch_6c.py
Safe to run twice (skips edits already applied)."""
import json, pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
ok = True


def patch_json(rel, fn):
    p = ROOT / rel
    d = json.loads(p.read_text(encoding="utf-8"))
    changed = fn(d)
    if changed:
        p.write_text(json.dumps(d, indent=2) + "\n", encoding="utf-8")
    print(("patched  " if changed else "already  ") + rel)


def patch_text(rel, old, new, marker):
    global ok
    p = ROOT / rel
    s = p.read_text(encoding="utf-8")
    if marker in s:
        print("already  " + rel); return
    if old not in s:
        print("FAILED   " + rel + "  (could not find: " + old.strip()[:60] + ")"); ok = False; return
    p.write_text(s.replace(old, new, 1), encoding="utf-8")
    print("patched  " + rel)


# 1. forecast request accepts random_seed
def f1(d):
    props = d["$defs"]["request"]["properties"]
    if "random_seed" in props: return False
    props["random_seed"] = {"type": "integer", "minimum": 0}
    return True
patch_json("contracts/schemas/forecast.schema.json", f1)

# 2. forecast() uses it
patch_text("python/core/forecast.py",
           'Forecaster(request["model"]).fit(',
           'Forecaster(request["model"], seed=request.get("random_seed", 0)).fit(',
           'request.get("random_seed"')

# 3. meal-spec response carries dish_names
def f3(d):
    resp = d["$defs"]["response"]
    if "dish_names" in resp["properties"]: return False
    resp["properties"]["dish_names"] = {"type": "object", "additionalProperties": {"type": "string"}}
    resp.setdefault("required", []).append("dish_names")
    return True
patch_json("contracts/schemas/simulate_meal_spec.schema.json", f3)

# 4. sim service returns dish_names
patch_text("python/sim_service/app.py",
           '"catalogue_median_carbon_score": sim.catalogue_median_carbon_score}',
           '"catalogue_median_carbon_score": sim.catalogue_median_carbon_score,\n'
           '                  "dish_names": {dish_id(n): n for n in DISHES}}',
           '"dish_names"')
patch_text("python/sim_service/app.py",
           "from fastapi import",
           "from simulator.catalogue import DISHES, dish_id\nfrom fastapi import",
           "from simulator.catalogue import DISHES, dish_id")

print("ALL DONE" if ok else "SOME EDITS FAILED - paste the output to Claude")
sys.exit(0 if ok else 1)
