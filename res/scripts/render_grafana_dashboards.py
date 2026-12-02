#!/usr/bin/env python3
"""Expand {{sql:<path>}} references in Grafana sources.

Sources:   conf/grafana/dashboards/*.json, conf/grafana/provisioning/**
Rendered:  conf/grafana/rendered/{dashboards,provisioning}/

Usage: render_grafana_dashboards.py [render|--check]
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "conf/grafana")
RENDERED = os.path.join(SRC, "rendered")
PLACEHOLDER = re.compile(r'"\{\{sql:([^}]+)\}\}"')

_cache = {}


def render_sql(rel):
    if rel in _cache:
        return _cache[rel]
    env = dict(os.environ)
    env["REPO_ROOT"] = ROOT
    env["SQL_RENDER_MODE"] = "grafana"
    proc = subprocess.run(
        ["bash", "-c", 'source "$REPO_ROOT/res/scripts/lib-sql.sh"; sql_render "$1"', "x", rel],
        env=env, cwd=ROOT, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        sys.exit("sql_render failed for %s: %s" % (rel, proc.stderr.strip()))
    _cache[rel] = proc.stdout.rstrip("\n")
    return _cache[rel]


def expand(text):
    def repl(m):
        return json.dumps(render_sql(m.group(1)))
    return PLACEHOLDER.sub(repl, text)


def render_dir(src, dst):
    for dirpath, _dirs, files in os.walk(src):
        for fn in sorted(files):
            s = os.path.join(dirpath, fn)
            d = os.path.join(dst, os.path.relpath(s, src))
            os.makedirs(os.path.dirname(d), exist_ok=True)
            if fn.endswith((".json", ".yaml", ".yml")):
                with open(s) as f:
                    open(d, "w").write(expand(f.read()))
            else:
                shutil.copy2(s, d)


def mirror(src, dst):
    """Sync src into dst file-by-file, preserving dst directory inodes.

    The running stack bind-mounts rendered/dashboards and
    rendered/provisioning into Grafana. Removing and recreating those
    directories unlinks the mounted inodes, so the container keeps reading
    dead directories until it is recreated. In-place writes keep the mounts
    live.
    """
    os.makedirs(dst, exist_ok=True)
    want = set()
    for dirpath, _dirs, files in os.walk(src):
        rel = os.path.relpath(dirpath, src)
        target_dir = os.path.normpath(os.path.join(dst, rel))
        os.makedirs(target_dir, exist_ok=True)
        for fn in files:
            s = os.path.join(dirpath, fn)
            d = os.path.join(target_dir, fn)
            want.add(os.path.relpath(d, dst))
            with open(s, "rb") as f:
                data = f.read()
            old = None
            if os.path.exists(d):
                with open(d, "rb") as f:
                    old = f.read()
            if old != data:
                with open(d, "wb") as f:
                    f.write(data)
    for dirpath, _dirs, files in os.walk(dst, topdown=False):
        for fn in files:
            p = os.path.join(dirpath, fn)
            if os.path.relpath(p, dst) not in want:
                os.remove(p)
        if os.path.relpath(dirpath, dst) != "." and not os.listdir(dirpath):
            os.rmdir(dirpath)


def build(dst):
    tmp = tempfile.mkdtemp(prefix="gw-grafana-render-")
    try:
        render_dir(os.path.join(SRC, "dashboards"), os.path.join(tmp, "dashboards"))
        render_dir(os.path.join(SRC, "provisioning"), os.path.join(tmp, "provisioning"))
        mirror(tmp, dst)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def tree_files(root):
    out = {}
    for dirpath, _dirs, files in os.walk(root):
        for fn in files:
            p = os.path.join(dirpath, fn)
            out[os.path.relpath(p, root)] = open(p, "rb").read()
    return out


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "render"
    if mode == "render":
        build(RENDERED)
        print("[render-grafana] wrote %s" % os.path.relpath(RENDERED, ROOT))
        return
    if mode == "--check":
        tmp = tempfile.mkdtemp(prefix="gw-grafana-render-")
        try:
            build(tmp)
            got, exp = tree_files(tmp), tree_files(RENDERED)
            stale = sorted(k for k in set(got) | set(exp) if got.get(k) != exp.get(k))
            if stale:
                sys.exit("rendered Grafana tree is stale (%s); run res/scripts/render-grafana-dashboards.sh"
                         % ", ".join(stale))
            print("[render-grafana] rendered tree is current")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        return
    sys.exit("usage: render_grafana_dashboards.py [render|--check]")


if __name__ == "__main__":
    main()
