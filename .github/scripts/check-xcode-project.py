#!/usr/bin/env python3
"""Fail if the checked-in Xcode project disagrees with Sources/ on disk.

Xcode only compiles files listed in project.pbxproj, while SwiftPM globs
Sources/ — so a PR adding (or deleting) a .swift file without updating the
pbxproj stays green under `swift build`/`swift test` and then fails in
Xcode Cloud after merge. This check closes that gap with no Mac runner:
it reconstructs each file reference's group path and diffs it against
the .swift files actually on disk, in both directions.

Usage: check-xcode-project.py [--project <pbxproj>] [--sources <SourcesDir>]
"""

import argparse
import os
import re
import sys

OPEN_RE = re.compile(r"^\s*([0-9A-F]{16,}) (?:/\* .*? \*/ )?= \{$")
REF_RE = re.compile(
    r"^\s*([0-9A-F]{16,}) /\* (.+?) \*/ = \{isa = PBXFileReference; .*?path = (\S+?);"
)
BUILD_RE = re.compile(r"^\s*([0-9A-F]{16,}) /\* .*? in Sources \*/")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", default="apps/ios/DollarDen.xcodeproj/project.pbxproj")
    ap.add_argument("--sources", default="apps/ios/Sources")
    args = ap.parse_args()

    filerefs = {}  # id -> filename (swift only)
    groups = {}  # id -> {"path": str|None, "children": [ids]}
    build_ids = set()  # build-file ids in PBXSourcesBuildPhase(s)

    current = None
    current_kind = None
    in_children = False
    in_files = False
    in_sources_phase = False

    with open(args.project, encoding="utf-8") as f:
        for line in f:
            m = OPEN_RE.match(line)
            if m:
                current = m.group(1)
                current_kind = None
                in_children = in_files = False
                continue
            if line.strip() == "};":
                current = current_kind = None
                in_children = in_files = in_sources_phase = False
                continue
            if current is None:
                continue
            if "isa = PBXGroup" in line:
                current_kind = "group"
                groups[current] = {"path": None, "children": []}
                continue
            if "isa = PBXSourcesBuildPhase" in line:
                current_kind = "phase"
                in_sources_phase = True
                continue
            if current_kind == "group" and not in_children:
                pm = re.search(r"path = (\S+?);", line)
                if pm and groups[current]["path"] is None:
                    groups[current]["path"] = pm.group(1)
                if "children = (" in line:
                    in_children = True
                continue
            if in_children:
                cm = re.match(r"^\s*([0-9A-F]{16,})", line)
                if cm:
                    groups[current]["children"].append(cm.group(1))
                if ");" in line:
                    in_children = False
                continue
            if in_sources_phase and "files = (" in line:
                in_files = True
                continue
            if in_files:
                bm = BUILD_RE.match(line)
                if bm:
                    build_ids.add(bm.group(1))
                if ");" in line:
                    in_files = False
                continue

    with open(args.project, encoding="utf-8") as f:
        for line in f:
            m = REF_RE.match(line)
            if m and m.group(2).endswith(".swift"):
                filerefs[m.group(1)] = m.group(2)

    parent = {}
    for gid, info in groups.items():
        for child in info["children"]:
            parent[child] = gid

    def relpath(fid):
        parts = []
        node = parent.get(fid)
        while node is not None:
            info = groups.get(node)
            if info and info["path"] and info["path"] != "Sources":
                parts.append(info["path"])
            node = parent.get(node)
        return "/".join(list(reversed(parts)) + [filerefs[fid]])

    referenced = {relpath(fid) for fid in filerefs}

    on_disk = set()
    for dirpath, _, filenames in os.walk(args.sources):
        for fn in filenames:
            if fn.endswith(".swift"):
                on_disk.add(os.path.relpath(os.path.join(dirpath, fn), args.sources))

    # Every grouped swift file must also be compiled.
    uncompiled = sorted(
        filerefs[fid] for fid in filerefs if fid not in build_file_refs(args.project)
    )

    errors = []
    for missing in sorted(on_disk - referenced):
        errors.append(f"on disk but not in Xcode project: {missing}")
    for stale in sorted(referenced - on_disk):
        errors.append(f"in Xcode project but missing on disk: {stale}")
    errors.extend(f"referenced but not in Sources build phase: {n}" for n in uncompiled)

    if errors:
        print("Xcode project is out of sync with Sources/:")
        for e in errors:
            print(f"  - {e}")
        return 1
    print(f"OK: {len(on_disk)} source files match the Xcode project.")
    return 0


def build_file_refs(project_path):
    """fileRef ids listed in PBXSourcesBuildPhase sections."""
    refs = set()
    with open(project_path, encoding="utf-8") as f:
        content = f.read()
    for m in re.finditer(
        r"/\* (.+?) in Sources \*/ = \{isa = PBXBuildFile; fileRef = ([0-9A-F]{16,})",
        content,
    ):
        refs.add(m.group(2))
    return refs


if __name__ == "__main__":
    sys.exit(main())
