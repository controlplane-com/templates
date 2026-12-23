#!/usr/bin/env python3
"""Generates catalog-compare.json: templates grouped by engine and by the protocol they speak, with the questions
that decide between them, plus one cross-engine list of the options that survive losing a whole location.

Every template whose catalog.yaml has `modes` contributes one option per mode. Options that share an `engine` form a
group. For each decision field on which a group's options differ, the file lists one fixed question and which options
each answer leads to, so an agent asks what actually separates the candidates before recommending one.
The questions and answer wording live here, once per field; catalog.yaml holds only enumerated values.

Usage:
  python3 .github/scripts/catalog_compare.py          # rewrite catalog-compare.json
  python3 .github/scripts/catalog_compare.py --check  # exit 1 when it is stale (CI)
Requires: pip install pyyaml. Reads the generated architecture blocks, so run catalog_architecture.py first.
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from validate_catalog import ROOT, discover_templates, load_yaml  # noqa: E402

OUTPUT = ROOT / "catalog-compare.json"

# Ordered most decisive first. Each: how to read the value from an option, the question, and the answer per value.
QUESTIONS = [
    {
        "field": "failover.acrossLocations",
        "question": "Must it keep serving when a whole location (cloud region) is lost, and must that happen without an operator?",
        "answers": {
            "none": "No; one location is enough (or each location may be a separate copy)",
            "manual": "Yes, but an operator may promote a standby by hand",
            "automatic": "Yes, automatically",
            "n/a": "Not applicable",
        },
    },
    {
        "field": "writeModel",
        "question": "Must more than one location or node accept writes at the same time?",
        "answers": {
            "single-node": "No; one server is enough",
            "single-primary": "No; one writable primary with standby replicas is enough (writes from far away travel to it)",
            "multi-primary": "Yes; every location writes locally, and conflicting updates are resolved by the latest write",
            "distributed": "Yes, with strong consistency: data is sharded and every write is agreed by consensus",
            "none": "It stores no data of its own",
        },
    },
    {
        "field": "replication",
        "question": "If the serving node fails, may the last few seconds of writes already acknowledged to the client be lost?",
        "answers": {
            "none": "There is no replica: recovery is from backups or snapshots",
            "async": "Yes, that is acceptable (asynchronous replication)",
            "sync": "No; a commit must wait until a replica has it (synchronous replication)",
            "consensus": "No; a majority acknowledges every write",
            "last-write-wins": "Each location keeps its own writes; rows not yet replicated from a lost location can be lost, and concurrent updates keep the latest",
        },
    },
    {
        "field": "failover.withinLocation",
        "question": "If one node fails, must another take over automatically, or can it wait for the platform to restart it?",
        "answers": {
            "none": "Waiting for a restart is fine (minutes of downtime)",
            "manual": "An operator promotes a standby",
            "automatic": "Another node takes over automatically",
            "n/a": "Not applicable",
        },
    },
    {
        "field": "pointInTimeRestore",
        "question": "Do you need to restore to an exact moment (point-in-time recovery), or are scheduled backups enough?",
        "answers": {True: "Point-in-time recovery is needed", False: "Scheduled backups or snapshots are enough"},
    },
]


def read(option, field):
    node = option
    for part in field.split("."):
        node = node.get(part) if isinstance(node, dict) else None
    return node


def options_of(name, entry):
    out = []
    for mode in entry["modes"]:
        shape = entry["architecture"][mode["name"]]
        locations = shape["locations"]["default"]
        out.append({
            "id": f"{name}/{mode['name']}",
            "template": name,
            "mode": mode["name"],
            "title": entry["title"],
            **({"set": mode["set"]} if mode.get("set") else {}),
            "writeModel": mode["writeModel"],
            "replication": mode["replication"],
            "failover": mode["failover"],
            "locations": "one per GVC location (separate copies)" if locations == "gvc" else locations,
            "pointInTimeRestore": any(b["pointInTimeRestore"] for b in entry.get("backups", [])),
            "backupDestinations": sorted({d for b in entry.get("backups", []) for d in b["destinations"]}),
            "publicByDefault": sorted(w["role"] for w in shape["workloads"]
                                      if (w.get("public") or {}).get("default") and w.get("enabledByDefault", True)),
            "defaultTotal": shape["defaultTotal"],
        })
    return out


def build():
    templates = discover_templates()
    groups = {}
    for name in sorted(templates):
        path = ROOT / name / "catalog.yaml"
        entry = load_yaml(path) if path.exists() else None
        if not entry or entry.get("internal") or not entry.get("modes") or not entry.get("architecture"):
            continue
        options = options_of(name, entry)
        for option in options:
            option["engine"] = entry["engine"]
        groups.setdefault(("engine", entry["engine"]), []).extend(options)
        # Templates that speak the same protocol answer the same request ("distributed SQL with Postgres drivers",
        # "an S3 endpoint"), whatever their engine
        for option in options:
            option["category"] = entry.get("category")
        for protocol in entry.get("compatibleWith", []):
            groups.setdefault(("protocol", protocol), []).extend(options)
    result = []
    for kind, group in sorted(groups):
        options = groups[(kind, group)]
        if len(options) < 2 or (kind == "protocol" and len({o["engine"] for o in options}) < 2):
            continue
        questions = []
        for q in QUESTIONS:
            by_value = {}
            for option in options:
                by_value.setdefault(json.dumps(read(option, q["field"])), []).append(option["id"])
            if len(by_value) < 2:
                continue
            answers = []
            for key, ids in by_value.items():
                value = json.loads(key)
                label = q["answers"].get(value, f"{value}")
                answers.append({"value": value, "answer": label, "options": ids})
            questions.append({"field": q["field"], "question": q["question"], "answers": answers})
        result.append({kind: group, "options": options, "decidingQuestions": questions})
    # One cross-engine view for "keep working if a region goes down": engine groups never put tidb next to pgedge
    seen, survives = set(), []
    for options in groups.values():
        for o in options:
            if o["id"] in seen or o["failover"]["acrossLocations"] not in ("automatic", "manual"):
                continue
            seen.add(o["id"])
            survives.append({k: o[k] for k in ("id", "engine", "category", "writeModel", "replication")}
                            | {"acrossLocations": o["failover"]["acrossLocations"], "locations": o["locations"]})
    survives.sort(key=lambda o: (o["category"] or "", o["id"]))
    return {
        "description": (
            "Templates grouped by engine, and also by the protocol they speak (one group per protocol "
            "whose members run more than one engine). Each option is one template in one mode. decidingQuestions lists, most "
            "decisive first, every question whose answer changes which option fits, and the options each answer "
            "leads to. Before recommending an option, ask the user each deciding question they have not already "
            "answered, explaining what each answer costs or risks; defaultTotal gives each option's default resources."
            " When sizing, say these are the template's defaults, not a load-tested production size, and name the "
            "setting that scales each workload (the valuesPath on its replicasPerLocation in the template's "
            "architecture block); resources are cpu cores and GiB, never prices. publicByDefault names the workloads reachable from the internet "
            "on a default install; the template's architecture block gives each workload's public.valuesPath, the setting "
            "that changes it (none means it cannot be made private)."
        ),
        "generatedBy": ".github/scripts/catalog_compare.py from every catalog.yaml with modes; do not edit (CI fails on drift)",
        "survivesLocationLoss": {
            "description": (
                "Every option, across engines and categories, that keeps serving after a whole location (cloud region) "
                "is lost: acrossLocations automatic needs no operator, manual needs one to promote a standby. For a "
                "region-outage request, consider every option of the requested category here, then ask what separates "
                "them (write model, replication, protocol) before recommending one."
            ),
            "options": survives,
        },
        "groups": result,
    }


def main(args):
    text = json.dumps(build(), indent=2, ensure_ascii=False) + "\n"
    current = OUTPUT.read_text(encoding="utf-8") if OUTPUT.exists() else ""
    if text == current:
        return 0
    if "--check" in args:
        print(f"FAIL {OUTPUT.name} is stale; run: python3 .github/scripts/catalog_compare.py")
        return 1
    OUTPUT.write_text(text, encoding="utf-8")
    print(f"updated {OUTPUT.name}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
