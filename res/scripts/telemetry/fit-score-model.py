#!/usr/bin/env python3
"""RETIRED retention-score fit (AUDIT-SCORING-2026-11-29, kept for audit trail).

Retired 2026-11-29: the learned composite's signal was a session-length
artifact (holdout AUC 0.536 without logturns) and repeat-use is habit, not
quality. The headline quality risk is now the mean of the EB-shrunk
behavioral rates, computed in the p50 SQL. This script still runs and
writes scoring_model_weights for historical comparison only; nothing in
the serving path reads it.

Original purpose: fit the retention-anchored model score.

Label: session_model_facts.returned (same key used the same model in a later
session within 7 days). Rows with censored=1 or an incomplete 7-day label
window (last_ts > now-7d) are excluded.

Features (identical definitions in the v2 score SQL):
  x1 rej_post   EB-shrunk follow-up rejection rate
  x2 sw_post    EB-shrunk cause-specific switch hazard (per transition)
  x3 ca_post    EB-shrunk client cancel rate
  x4 ab_post    EB-shrunk provider abort rate
  x5 fric       friction / turns / 100
  x6 logturns   log1p(turns) / 10

EB prior per factor: method of moments across models (AUDIT-SCORING Phase 2).
Per model aggregate (k, n), weights n: mu = sum(k)/sum(n);
v_obs = sum(n*(k/n - mu)^2)/sum(n); sampling var = mu*(1-mu)*M/sum(n);
v_true = max(v_obs - sampling, 1e-6); rho = min(v_true/(mu*(1-mu)), 1);
kappa = max(1/rho - 1, 0). Posterior mean = (k + kappa*mu)/(n + kappa).
The prior is stored WITH the weights (migration 000022) so the score SQL
applies exactly the prior the fit used.

Model: L2-regularized logistic regression (scipy L-BFGS). Time-split holdout:
train last_ts <= now-37d, validate (now-37d, now-7d]. Reports AUC + Brier.
Writes one versioned row to llm_gateway.scoring_model_weights.

Env: CLICKHOUSE_HOST/PORT, CH_OPS_USER/CH_OPS_PASSWORD (source repo .env).
Run via res/scripts/telemetry/fit-score-model.sh (uv provides numpy/scipy).
"""
import math
import os
import sys
import time
import urllib.request
import base64
from datetime import datetime, timezone

import numpy as np
from scipy.optimize import minimize

HOST = os.environ.get("CLICKHOUSE_HOST", "localhost")
PORT = os.environ.get("CLICKHOUSE_PORT", "8123")
USER = os.environ.get("CH_OPS_USER", "ops_admin")
PASSWORD = os.environ.get("CH_OPS_PASSWORD")
if not PASSWORD:
    sys.exit("CH_OPS_PASSWORD not set (source repo .env)")
DB = os.environ.get("DATABASE", "llm_gateway")
URL = f"http://{HOST}:{PORT}/"
AUTH = base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()


def ch(query: str) -> str:
    req = urllib.request.Request(
        URL, data=query.encode(), headers={"Authorization": f"Basic {AUTH}"}
    )
    with urllib.request.urlopen(req, timeout=600) as resp:
        return resp.read().decode()


COLS = [
    "session_id", "model", "key_id", "first_ts", "last_ts", "turns",
    "followup_turns", "rej_turns", "friction", "streams", "cancels", "aborts",
    "transitions", "switch_away", "arrivals", "migrated_turns", "censored",
    "returned", "build_version",
]


def fetch_rows():
    tsv = ch(
        "SELECT " + ", ".join(COLS) + f" FROM {DB}.session_model_facts "
        "FORMAT TabSeparated"
    )
    rows = []
    now = time.time()
    for line in tsv.splitlines():
        if not line:
            continue
        f = line.split("\t")
        r = dict(zip(COLS, f))
        last_ts = datetime.fromisoformat(r["last_ts"]).replace(
            tzinfo=timezone.utc
        ).timestamp()
        if int(r["censored"]) == 1:
            continue
        if last_ts > now - 7 * 86400:
            continue  # retention label window incomplete
        rows.append(
            {
                "model": r["model"],
                "last_ts": last_ts,
                "turns": int(r["turns"]),
                "fu": int(r["followup_turns"]),
                "rej": int(r["rej_turns"]),
                "fric": int(r["friction"]),
                "st": int(r["streams"]),
                "ca": int(r["cancels"]),
                "ab": int(r["aborts"]),
                "tr": int(r["transitions"]),
                "sw": int(r["switch_away"]),
                "y": int(r["returned"]),
            }
        )
    return rows


def fleet_prior(rows, kkey, nkey):
    """Method-of-moments beta-binomial prior across model aggregates."""
    agg = {}
    for r in rows:
        if r[nkey] > 0:
            a = agg.setdefault(r["model"], [0, 0])
            a[0] += r[kkey]
            a[1] += r[nkey]
    if not agg:
        return 0.0, 1e6
    total_n = sum(n for _, n in agg.values())
    m = len(agg)
    mu = sum(k for k, _ in agg.values()) / total_n
    if mu <= 0.0 or mu >= 1.0:
        return mu, 1e6
    v_obs = sum(n * (k / n - mu) ** 2 for k, n in agg.values()) / total_n
    sampling = mu * (1 - mu) * m / total_n
    v_true = max(v_obs - sampling, 1e-6)
    rho = min(v_true / (mu * (1 - mu)), 1.0)
    kappa = max(1.0 / rho - 1.0, 0.0)
    return mu, kappa


def post(k, n, mu, kappa):
    if n + kappa == 0:
        return mu
    return (k + kappa * mu) / (n + kappa)


def features(rows):
    priors = {
        "rej": fleet_prior(rows, "rej", "fu"),
        "sw": fleet_prior(rows, "sw", "tr"),
        "ca": fleet_prior(rows, "ca", "st"),
        "ab": fleet_prior(rows, "ab", "st"),
    }
    X, y, groups = [], [], []
    for r in rows:
        mu_r, k_r = priors["rej"]
        mu_s, k_s = priors["sw"]
        mu_c, k_c = priors["ca"]
        mu_a, k_a = priors["ab"]
        X.append(
            [
                post(r["rej"], r["fu"], mu_r, k_r),
                post(r["sw"], r["tr"], mu_s, k_s),
                post(r["ca"], r["st"], mu_c, k_c),
                post(r["ab"], r["st"], mu_a, k_a),
                (r["fric"] / r["turns"] / 100.0) if r["turns"] else 0.0,
                math.log1p(r["turns"]) / 10.0,
            ]
        )
        y.append(r["y"])
        groups.append(r["last_ts"])
    return np.array(X), np.array(y), np.array(groups), priors


def sigmoid(z):
    return 1.0 / (1.0 + np.exp(-z))


def fit(X, y, l2=1.0):
    n, d = X.shape
    Xb = np.hstack([np.ones((n, 1)), X])

    def loss(w):
        z = Xb @ w
        p = sigmoid(z)
        eps = 1e-12
        ll = -np.sum(y * np.log(p + eps) + (1 - y) * np.log(1 - p + eps))
        return ll + 0.5 * l2 * np.sum(w[1:] ** 2)

    def grad(w):
        p = sigmoid(Xb @ w)
        g = Xb.T @ (p - y)
        g[1:] += l2 * w[1:]
        return g

    res = minimize(loss, np.zeros(d + 1), jac=grad, method="L-BFGS-B")
    return res.x


def auc(y, p):
    order = np.argsort(p)
    ranks = np.empty(len(p))
    ranks[order] = np.arange(1, len(p) + 1)
    pos = y == 1
    n_pos = pos.sum()
    n_neg = len(y) - n_pos
    if n_pos == 0 or n_neg == 0:
        return float("nan")
    return (ranks[pos].sum() - n_pos * (n_pos + 1) / 2) / (n_pos * n_neg)


def raw_features(rows):
    """Sensitivity variant: unshrunk rates (0 when no evidence)."""
    X = []
    for r in rows:
        X.append(
            [
                r["rej"] / r["fu"] if r["fu"] else 0.0,
                r["sw"] / r["tr"] if r["tr"] else 0.0,
                r["ca"] / r["st"] if r["st"] else 0.0,
                r["ab"] / r["st"] if r["st"] else 0.0,
                (r["fric"] / r["turns"] / 100.0) if r["turns"] else 0.0,
                math.log1p(r["turns"]) / 10.0,
            ]
        )
    return np.array(X)


def val_metrics(X, y, train, val, l2):
    w = fit(X[train], y[train], l2=l2)
    p = sigmoid(np.hstack([np.ones((val.sum(), 1)), X[val]]) @ w)
    return w, p, auc(y[val], p)


def main():
    rows = fetch_rows()
    if len(rows) < 50:
        sys.exit(f"too few labelled rows ({len(rows)}); need >= 50")
    X, y, ts, priors = features(rows)
    now = time.time()
    split = now - 37 * 86400
    train = ts <= split
    val = ~train
    if train.sum() < 30 or val.sum() < 20:
        sys.exit(
            f"insufficient split: train={train.sum()} val={val.sum()}"
        )
    w, p_val, val_auc = val_metrics(X, y, train, val, 1.0)
    brier = float(np.mean((p_val - y[val]) ** 2))
    names = ["intercept", "w_rej", "w_sw", "w_ca", "w_ab", "w_fric", "w_logturns"]
    print("[fit-score] rows:", len(rows), "train:", int(train.sum()),
          "val:", int(val.sum()))
    print("[fit-score] priors (mu, kappa):", priors)
    for name, coef in zip(names, w):
        print(f"[fit-score] {name} = {coef:.6f}")
    print(f"[fit-score] val AUC = {val_auc:.4f}  Brier = {brier:.4f}")
    print("[fit-score] calibration (decile: n, mean_pred, observed):")
    edges = np.linspace(0.0, 1.0, 11)
    yv = y[val]
    for i in range(10):
        m = (p_val >= edges[i]) & (p_val < edges[i + 1] if i < 9 else p_val <= 1.0)
        if m.sum() == 0:
            continue
        print(f"[fit-score]   {edges[i]:.1f}-{edges[i+1]:.1f}: "
              f"{int(m.sum())}, {p_val[m].mean():.3f}, {yv[m].mean():.3f}")
    sens = []
    for l2 in (0.1, 10.0):
        _, _, a = val_metrics(X, y, train, val, l2)
        sens.append(f"l2={l2}:auc={a:.4f}")
        print(f"[fit-score] sensitivity l2={l2}: val AUC = {a:.4f}")
    Xr = raw_features(rows)
    _, _, a_raw = val_metrics(Xr, y, train, val, 1.0)
    sens.append(f"raw-rates:auc={a_raw:.4f}")
    print(f"[fit-score] sensitivity raw rates (no shrinkage): val AUC = {a_raw:.4f}")
    _, _, a_nolt = val_metrics(X[:, :5], y, train, val, 1.0)
    sens.append(f"no-logturns:auc={a_nolt:.4f}")
    print(f"[fit-score] sensitivity without logturns: val AUC = {a_nolt:.4f}")
    if not math.isfinite(val_auc) or val_auc < 0.5:
        print("[fit-score] WARNING: holdout AUC <= 0.5; weights not written")
        sys.exit(1)
    version = int(now)
    notes = (
        f"time-split holdout; train<={int(split)}; l2=1.0; "
        f"sensitivity {','.join(sens)}"
    ).replace("'", "")
    vals = ", ".join(f"{c:.8f}" for c in w)
    prior_vals = ", ".join(
        f"{priors[f][0]:.8f}, {priors[f][1]:.8f}"
        for f in ("rej", "sw", "ca", "ab")
    )
    sql_path = os.path.join(
        os.path.dirname(os.path.abspath(__file__)),
        "..", "..", "..", "conf", "sql", "ops", "fit-score-model", "insert-weights.sql",
    )
    with open(sql_path, encoding="utf-8") as fh:
        insert_sql = fh.read()
    for token, value in (
        ("{db:String}", DB),
        ("{version:UInt64}", str(version)),
        ("{vals:String}", vals),
        ("{prior_vals:String}", prior_vals),
        ("{train_rows:UInt64}", str(int(train.sum()))),
        ("{val_rows:UInt64}", str(int(val.sum()))),
        ("{val_auc:Float64}", f"{val_auc:.6f}"),
        ("{val_brier:Float64}", f"{brier:.6f}"),
        ("{notes:String}", notes),
    ):
        insert_sql = insert_sql.replace(token, value)
    ch(insert_sql)
    print(f"[fit-score] weights written: version={version}")


if __name__ == "__main__":
    main()