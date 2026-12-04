#!/usr/bin/env python3
"""Check an `inventory` report against the contract of webong/ext docs/adr-inventory.md.

This mirrors `Decode` and `Validate` in webong/ext src/ctx/system/service/inventory, and it is
held to the same fixtures (fixtures/v1/cases.json, copied from webong/ext
tests/fixtures/system/inventory/v1): `validate.py --fixtures` checks every report there gets its
recorded code.

    validate.py REPORT.json      exit 0 when valid, 1 with the reason otherwise
    validate.py --fixtures       check this validator against the fixtures
"""
import json
import os
import re
import sys

MAX_REPORT_BYTES = 4 << 20
MAX_SCOPES, MAX_INSTALLATIONS, MAX_INSTANCES, MAX_PROGRAMS, MAX_FIELD = 64, 20000, 5000, 256, 1024
SCOPE_KINDS = {"system", "user", "project", "environment"}
INSTANCE_STATES = {"running", "paused", "stopped", "unknown"}
# Collection statuses and the reasons each allows (webong/ext src/ctx/system/internal/capability).
COVERAGE = {
    "complete": {""},
    "partial": {""},
    "permission-denied": {"", "permission"},
    "unsupported": {"unsupported", "tool_missing"},
    "unavailable": {"", "permission", "no_device", "tool_missing"},
}
RFC3339 = re.compile(r"^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(\.\d+)?([Zz]|[+-]\d{2}:\d{2})$")
FIELDS = {
    "report": {"version", "scopes", "installations", "instances"},
    "scope": {"id", "kind", "location", "coverage", "observed_at"},
    "coverage": {"state", "reason"},
    "installation": {"id", "scope", "kind", "package", "version", "provenance", "programs", "attributes"},
    "provenance": {"source", "requested"},
    "instance": {"id", "scope", "kind", "installation", "state", "attributes"},
}


class Invalid(Exception):
    code = "invalid"


class TooLarge(Exception):
    code = "too_large"


def fail(message):
    raise Invalid(message)


def shape(value, kind):
    if not isinstance(value, dict):
        fail(f"{kind} is not an object")
    unknown = set(value) - FIELDS[kind]
    if unknown:
        fail(f"{kind} has unknown fields {sorted(unknown)}")
    return value


def string(value, name, optional=False):
    if value is None and optional:
        return ""
    if not isinstance(value, str):
        fail(f"{name} is not a string")
    return value


def control(value):
    return any(ord(c) < 0x20 or ord(c) == 0x7F for c in value)


def field(value, name):
    if not isinstance(value, str) or value == "" or len(value.encode()) > MAX_FIELD or control(value):
        fail(name)
    return value


def absolute(path):
    return path.startswith("/") or (
        len(path) >= 3 and path[0].lower() in "abcdefghijklmnopqrstuvwxyz" and path[1] == ":" and path[2] in "\\/"
    )


def attributes(record, name):
    if "attributes" in record and not isinstance(record["attributes"], dict):
        fail(f"{name} attributes")


def listing(value, name):
    if value is None:
        return []
    if not isinstance(value, list):
        fail(f"{name} is not a list")
    return value


def validate(report):
    report = shape(report, "report")
    if type(report.get("version")) is not int or report["version"] != 1:
        fail("version")
    scopes = listing(report.get("scopes"), "scopes")
    installations = listing(report.get("installations"), "installations")
    instances = listing(report.get("instances"), "instances")
    if len(scopes) > MAX_SCOPES or len(installations) > MAX_INSTALLATIONS or len(instances) > MAX_INSTANCES:
        raise TooLarge("too many records")
    if not scopes:
        fail("no scopes")
    lists = {}
    for i, scope in enumerate(scopes):
        scope = shape(scope, "scope")
        sid = field(scope.get("id"), "scope id")
        if sid in lists:
            fail(f"scope {i} repeats an id")
        if scope.get("kind") not in SCOPE_KINDS:
            fail(f"scope {i} kind")
        location = string(scope.get("location"), "location", optional=True)
        if len(location.encode()) > MAX_FIELD or control(location):
            fail(f"scope {i} location")
        coverage = shape(scope.get("coverage"), "coverage")
        state = string(coverage.get("state"), "coverage state")
        reason = string(coverage.get("reason"), "coverage reason", optional=True)
        if reason not in COVERAGE.get(state, ()):
            fail(f"scope {i} coverage")
        observed = scope.get("observed_at")
        if not isinstance(observed, str) or not RFC3339.match(observed):
            fail(f"scope {i} observed_at")
        lists[sid] = state in ("complete", "partial")
    seen = set()
    for i, installation in enumerate(installations):
        installation = shape(installation, "installation")
        iid = field(installation.get("id"), "installation id")
        scope = string(installation.get("scope"), "installation scope")
        if not lists.get(scope):
            fail(f"installation {i} scope")
        if (scope, iid) in seen:
            fail(f"installation {i} repeats an id in its scope")
        seen.add((scope, iid))
        field(installation.get("kind"), "installation kind")
        field(installation.get("package"), "installation package")
        if string(installation.get("version"), "version", optional=True):
            field(installation["version"], "installation version")
        provenance = installation.get("provenance")
        if provenance is not None:
            provenance = shape(provenance, "provenance")
            if string(provenance.get("source"), "source", optional=True):
                field(provenance["source"], "provenance source")
            if provenance.get("requested") is not None and not isinstance(provenance["requested"], bool):
                fail("provenance requested")
        programs = listing(installation.get("programs"), "programs")
        if len(programs) > MAX_PROGRAMS:
            raise TooLarge("too many programs")
        if len(set(map(str, programs))) != len(programs):
            fail(f"installation {i} program")
        for program in programs:
            if not absolute(field(program, "program")):
                fail(f"installation {i} program")
        attributes(installation, f"installation {i}")
    instance_keys = set()
    for i, instance in enumerate(instances):
        instance = shape(instance, "instance")
        iid = field(instance.get("id"), "instance id")
        scope = string(instance.get("scope"), "instance scope")
        if not lists.get(scope):
            fail(f"instance {i} scope")
        if (scope, iid) in instance_keys:
            fail(f"instance {i} repeats an id in its scope")
        instance_keys.add((scope, iid))
        field(instance.get("kind"), "instance kind")
        link = string(instance.get("installation"), "installation", optional=True)
        if link and (scope, link) not in seen:
            fail(f"instance {i} names an installation the report does not list in its scope")
        if instance.get("state") not in INSTANCE_STATES:
            fail(f"instance {i} state")
        attributes(instance, f"instance {i}")


def decode(data):
    if len(data) > MAX_REPORT_BYTES:
        raise TooLarge("report over 4 MiB")
    try:
        report = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        fail(f"not JSON: {error}")
    validate(report)
    return report


def fixtures():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "v1", "cases.json")
    cases = json.load(open(path))
    failures = 0
    for case in cases["reports"]:
        try:
            decode(json.dumps(case["report"]).encode())
            code = None
        except (Invalid, TooLarge) as error:
            code = error.code
        if code != case["code"]:
            failures += 1
            print(f"fixture {case['name']!r}: got {code}, want {case['code']}", file=sys.stderr)
    print(f"{len(cases['reports']) - failures}/{len(cases['reports'])} fixture reports agree")
    return 1 if failures else 0


def main(argv):
    if argv[1:] == ["--fixtures"]:
        return fixtures()
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    data = sys.stdin.buffer.read() if argv[1] == "-" else open(argv[1], "rb").read()
    try:
        decode(data)
    except (Invalid, TooLarge) as error:
        print(f"{error.code}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
