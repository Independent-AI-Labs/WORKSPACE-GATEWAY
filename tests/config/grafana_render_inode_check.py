#!/usr/bin/env python3
"""Regression: build() must preserve destination directory inodes.

The stack bind-mounts conf/grafana/rendered/{dashboards,provisioning} into
Grafana. A render that removes and recreates those directories unlinks the
mounted inodes and breaks live provisioning (2026-11-28 incident). Usage:
grafana_render_inode_check.py <renderer.py>
"""
import os
import runpy
import shutil
import sys
import tempfile

_ns = runpy.run_path(sys.argv[1])
build = _ns["build"]
tree_files = _ns["tree_files"]

dst = tempfile.mkdtemp(prefix="gw-render-inode-")
try:
    for sub in ("dashboards", "provisioning"):
        os.makedirs(os.path.join(dst, sub))
    stale = os.path.join(dst, "dashboards", "stale.json")
    with open(stale, "w") as f:
        f.write("{}")
    before = {sub: os.stat(os.path.join(dst, sub)).st_ino
              for sub in ("dashboards", "provisioning")}
    build(dst)
    after = {sub: os.stat(os.path.join(dst, sub)).st_ino
             for sub in ("dashboards", "provisioning")}
    if before != after:
        sys.exit("directory inodes changed across render: %s -> %s" % (before, after))
    if os.path.exists(stale):
        sys.exit("stale file survived the render")
    fresh = tempfile.mkdtemp(prefix="gw-render-fresh-")
    try:
        build(fresh)
        want = tree_files(fresh)
        got = tree_files(dst)
        if want != got:
            sys.exit("in-place render differs from a fresh render")
    finally:
        shutil.rmtree(fresh, ignore_errors=True)
finally:
    shutil.rmtree(dst, ignore_errors=True)
print("[inode-check] render preserves mounted directory inodes")
