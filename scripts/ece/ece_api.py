#!/usr/bin/env python3
"""Helper utilities for Elastic Cloud Enterprise (ECE) deployment scripts."""
import argparse
import base64
from datetime import datetime, timezone
import http.client
import json
import os
from pathlib import Path
import ssl
import sys
import time
from urllib.parse import urlparse


def _iso_utc(epoch):
    return datetime.fromtimestamp(float(epoch), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _dep_status(dep):
    resources = dep.get("resources") or {}
    if isinstance(resources, dict):
        es_list = resources.get("elasticsearch") or []
        if es_list and isinstance(es_list[0], dict):
            st = (es_list[0].get("info") or {}).get("status")
            if isinstance(st, str) and st:
                return st.lower()
    return "unknown"


def _sort_key(dep):
    st = _dep_status(dep)
    active = 0 if st in ("stopped", "stopping") else 1
    meta = dep.get("metadata") if isinstance(dep.get("metadata"), dict) else {}
    created = str(meta.get("created_at") or meta.get("last_modified") or "")
    modified = str(meta.get("last_modified") or "")
    return (active, created, modified, str(dep.get("name") or ""))


def find_deployment(args):
    try:
        doc = json.load(sys.stdin)
    except Exception:
        print("|")
        return
    deps = [
        d
        for d in (doc.get("deployments") or [])
        if isinstance(d, dict) and str(d.get("name") or "").startswith("eck-flow-")
    ]
    if not deps:
        print("|")
        return
    wanted = (args.name or "").strip()
    explicit = bool((args.explicit or "").strip())

    exact = [d for d in deps if d.get("name") == wanted]
    exact.sort(key=_sort_key, reverse=True)
    if exact:
        chosen = exact[0]
        print(f"{chosen.get('id', '')}|{chosen.get('name', '')}")
        return

    if explicit:
        print("|")
        return

    deps.sort(key=_sort_key, reverse=True)
    active = [d for d in deps if _dep_status(d) not in ("stopped", "stopping")]
    chosen = active[0] if active else deps[0]
    print(f"{chosen.get('id', '')}|{chosen.get('name', '')}")


def status_summary(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    active_names = []
    if args.listing and os.path.isfile(args.listing):
        try:
            with open(args.listing, "r", encoding="utf-8") as lf:
                ldoc = json.load(lf)
            for item in ldoc.get("deployments") or []:
                nm = str((item or {}).get("name") or "")
                if nm.startswith("eck-flow-") and _dep_status(item) not in ("stopped", "stopping"):
                    active_names.append(nm)
        except Exception:
            pass

    dep_id = dep.get("id", "unknown")
    dep_name = dep.get("name", "unknown")
    resources = dep.get("resources") or {}

    es_ver = "unknown"
    kb_ver = "unknown"
    all_healthy = bool(dep.get("healthy", True))
    pending_parts = []

    for res_type in ("elasticsearch", "kibana"):
        for res in resources.get(res_type) or []:
            info = res.get("info") or {}
            pi = info.get("plan_info") or {}
            if not info.get("healthy", False) or not pi.get("healthy", False):
                all_healthy = False
            if pi.get("pending"):
                pending_parts.append(f"{res_type}:{res.get('ref_id', res_type)}")
            cur_plan = ((pi.get("current") or {}).get("plan") or {}).get(res_type) or {}
            topo_insts = (info.get("topology") or {}).get("instances") or []
            running_vers = [
                i.get("service_version")
                for i in topo_insts
                if isinstance(i, dict) and i.get("service_running") and i.get("service_version")
            ]
            ver = running_vers[0] if running_vers else cur_plan.get("version", "unknown")
            if res_type == "elasticsearch" and es_ver == "unknown":
                es_ver = ver
            elif res_type == "kibana" and kb_ver == "unknown":
                kb_ver = ver

    pending_str = ",".join(pending_parts) if pending_parts else "none"
    print(f"Deployment: {dep_name} (ID: {dep_id})")
    if active_names:
        print(f"Active eck-flow-* Deployments: {len(active_names)} ({', '.join(sorted(active_names))})")
    print(f"Elasticsearch Version: {es_ver}")
    print(f"Kibana Version: {kb_ver}")
    print(f"Healthy: {'true' if all_healthy else 'false'}")
    print(f"Pending Plan: {pending_str}")


def clean_list(_args):
    try:
        d = json.load(sys.stdin)
        keep_name = os.environ.get("ECE_DEPLOYMENT_NAME", "")
        for dep in d.get("deployments", []):
            name = dep.get("name", "")
            if not name.startswith("eck-flow-"):
                continue

            should_delete = False
            if name != keep_name:
                should_delete = True
            else:
                is_healthy = True
                is_stopped = False
                for res_type in ["elasticsearch", "kibana"]:
                    for res in dep.get("resources", {}).get(res_type, []):
                        info = res.get("info", {})
                        if info.get("status") == "stopped":
                            is_stopped = True
                        if not info.get("healthy", True):
                            is_healthy = False

                if is_stopped or not is_healthy:
                    should_delete = True

            if should_delete:
                print(f"{dep.get('id')}|{name}")
    except Exception as e:
        print(f"Error parsing deployments: {e}", file=sys.stderr)


def app_report(_args):
    try:
        d = json.load(sys.stdin)
    except Exception:
        print("Error parsing stats.")
        return

    r_ok = int(d.get("reads_ok", 0))
    r_err = int(d.get("reads_err", 0))
    w_ok = int(d.get("writes_ok", 0))
    w_err = int(d.get("writes_err", 0))
    mode = d.get("mode", "unknown")
    started_ep = d.get("started_epoch")
    updated_ep = d.get("updated_epoch")
    elapsed = 0.0
    if isinstance(started_ep, (int, float)) and isinstance(updated_ep, (int, float)) and updated_ep > started_ep:
        elapsed = float(updated_ep - started_ep)

    print(f"Mode:   {mode}")
    print(f"Reads:  {r_ok} OK, {r_err} Failed")
    print(f"Writes: {w_ok} OK, {w_err} Failed")
    retried_ok = int(d.get("retried_ok", 0))
    retry_attempts = int(d.get("retry_attempts", 0))
    if retried_ok > 0 or retry_attempts > 0:
        print(f"Retries: {retried_ok} succeeded after retry ({retry_attempts} retry attempt(s))")
    if elapsed > 0:
        print(
            f"Window: {elapsed:.1f}s (avg {(w_ok + w_err) / elapsed:.2f} writes/s, {(r_ok + r_err) / elapsed:.2f} reads/s)"
        )
    lat = d.get("latency_ms")
    if isinstance(lat, dict) and lat.get("count", 0) > 0:
        print(
            f"Latency (ms): avg={lat.get('avg', 0):.1f}, p50={lat.get('p50', 0):.1f}, "
            f"p95={lat.get('p95', 0):.1f}, max={lat.get('max', 0):.1f} (n={lat.get('count', 0)})"
        )
    fw = [float(x) for x in (d.get("failed_windows") or []) if isinstance(x, (int, float))]
    if fw:
        first_utc = _iso_utc(min(fw))
        last_utc = _iso_utc(max(fw))
        first_loc = time.strftime("%H:%M:%S", time.localtime(min(fw)))
        last_loc = time.strftime("%H:%M:%S", time.localtime(max(fw)))
        print(
            f"Failures occurred between {first_utc} ({first_loc} local) and {last_utc} ({last_loc} local) "
            f"across {len(fw)} error second(s)."
        )
    else:
        print("No errors occurred during the test window.")


def rollback_list(_args):
    try:
        d = json.load(sys.stdin)
        for res_type in ["elasticsearch", "kibana", "integrations_server", "enterprise_search", "apm"]:
            for res in d.get("resources", {}).get(res_type, []):
                pi = res.get("info", {}).get("plan_info", {})
                if pi.get("pending"):
                    print(f"{res_type}|{res.get('ref_id')}")
    except Exception:
        pass


def _strip_bad_user_settings(es_plan_block):
    if not isinstance(es_plan_block, dict):
        return
    yaml_str = es_plan_block.get("user_settings_yaml")
    if isinstance(yaml_str, str):
        kept = [
            ln
            for ln in yaml_str.splitlines()
            if "this.setting.does.not.exist" not in ln and ln.strip()
        ]
        if kept:
            es_plan_block["user_settings_yaml"] = "\n".join(kept)
        else:
            es_plan_block.pop("user_settings_yaml", None)


def _extract_resource_plan(res, res_type, prefer_healthy_history=False):
    new_res = {}
    for k in ["region", "ref_id", "plan", "settings", "elasticsearch_cluster_ref_id"]:
        if k in res:
            new_res[k] = res[k]
    pi = (res.get("info") or {}).get("plan_info") or {}
    cur = pi.get("current") or {}
    chosen_plan = cur.get("plan") if isinstance(cur.get("plan"), dict) else new_res.get("plan")
    if prefer_healthy_history and (not cur.get("healthy", True) or cur.get("error")):
        for hist in reversed(pi.get("history") or []):
            if isinstance(hist, dict) and hist.get("healthy") is True and not hist.get("error"):
                if isinstance(hist.get("plan"), dict):
                    chosen_plan = hist["plan"]
                    break
    if isinstance(chosen_plan, dict):
        new_res["plan"] = json.loads(json.dumps(chosen_plan))
    if res_type == "elasticsearch" and isinstance(new_res.get("plan"), dict):
        if "deployment_template" not in new_res["plan"]:
            new_res["plan"]["deployment_template"] = {"id": "default"}
    return new_res


def fail_plan(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    out = {
        "prune_orphans": False,
        "name": dep.get("name"),
        "resources": {},
    }
    for res_type in ["elasticsearch", "kibana", "integrations_server", "enterprise_search", "apm"]:
        res_list = dep.get("resources", {}).get(res_type, [])
        new_res_list = []
        for res in res_list:
            new_res = _extract_resource_plan(res, res_type)
            if res_type == "elasticsearch" and "plan" in new_res:
                new_res["plan"].setdefault("elasticsearch", {})
                new_res["plan"]["elasticsearch"]["user_settings_yaml"] = 'this.setting.does.not.exist: "true"'
            new_res_list.append(new_res)
        if new_res_list:
            out["resources"][res_type] = new_res_list
    with open(args.outfile, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2)


def clean_plan(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    out = {
        "prune_orphans": False,
        "name": dep.get("name"),
        "resources": {},
    }
    for res_type in ["elasticsearch", "kibana", "integrations_server", "enterprise_search", "apm"]:
        res_list = dep.get("resources", {}).get(res_type, [])
        new_res_list = []
        for res in res_list:
            new_res = _extract_resource_plan(res, res_type, prefer_healthy_history=True)
            if res_type == "elasticsearch" and isinstance(new_res.get("plan"), dict):
                _strip_bad_user_settings(new_res["plan"].get("elasticsearch"))
            new_res_list.append(new_res)
        if new_res_list:
            out["resources"][res_type] = new_res_list
    with open(args.outfile, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2)


def modify_plan(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    out = {
        "prune_orphans": False,
        "name": dep.get("name"),
        "resources": {},
    }
    for res_type in ["elasticsearch", "kibana", "integrations_server", "enterprise_search", "apm"]:
        res_list = dep.get("resources", {}).get(res_type, [])
        new_res_list = []
        for res in res_list:
            new_res = _extract_resource_plan(res, res_type)
            if "plan" in new_res:
                if res_type == "elasticsearch":
                    _strip_bad_user_settings(new_res["plan"].get("elasticsearch"))
                if res_type in new_res["plan"] and isinstance(new_res["plan"][res_type], dict):
                    new_res["plan"][res_type]["version"] = args.version
                else:
                    new_res["plan"][res_type] = {"version": args.version}
            new_res_list.append(new_res)
        if new_res_list:
            out["resources"][res_type] = new_res_list
    with open(args.outfile, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2)


def _format_attempt_error(att):
    if not isinstance(att, dict):
        return "", ""
    parts = []
    failure_type = ""
    err = att.get("error")
    if isinstance(err, dict):
        failure_type = str(err.get("failure_type") or "")
        msg = err.get("message")
        if msg:
            parts.append(str(msg))
        details = err.get("details")
        if isinstance(details, dict):
            for k, v in details.items():
                parts.append(f"{k}: {v}")
    elif isinstance(err, str) and err:
        parts.append(err)

    for step in reversed(att.get("plan_attempt_log") or []):
        if not isinstance(step, dict):
            continue
        if step.get("status") in ("error", "failed") or step.get("failed") is True:
            for il in reversed(step.get("info_log") or []):
                if isinstance(il, dict) and il.get("message"):
                    m = str(il["message"])
                    if m not in parts:
                        parts.append(m)
                    det = il.get("details")
                    if isinstance(det, dict):
                        for k, v in det.items():
                            s = f"{k}: {v}"
                            if s not in parts:
                                parts.append(s)
                    break
            break
    joined = " | ".join(parts).replace("\n", " ")
    return failure_type, joined


def inspect_plan(args):
    """Emit JSON summary of current/pending plan execution and zone states."""
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    resources = dep.get("resources") or {}
    overall_healthy = bool(dep.get("healthy", True))
    any_pending = False
    active_steps = []
    zone_summary = []
    es_attempt = {}

    for res_type in ("elasticsearch", "kibana"):
        for res in resources.get(res_type) or []:
            info = res.get("info") or {}
            pi = info.get("plan_info") or {}
            if not info.get("healthy", False) or not pi.get("healthy", False):
                overall_healthy = False
            pend = pi.get("pending")
            cur = pi.get("current")
            if pend:
                any_pending = True
            att = pend if isinstance(pend, dict) else (cur if isinstance(cur, dict) else {})
            for step in att.get("plan_attempt_log") or []:
                if not isinstance(step, dict):
                    continue
                sid = step.get("step_id", "")
                st = step.get("status", "")
                stg = step.get("stage", "")
                last_msg = ""
                if step.get("info_log"):
                    last_msg = str((step["info_log"][-1] or {}).get("message") or "")
                active_steps.append(
                    {
                        "resource": res_type,
                        "step_id": sid,
                        "status": st,
                        "stage": stg,
                        "duration_ms": step.get("duration_in_millis"),
                        "message": last_msg[:180],
                    }
                )
            for inst in ((info.get("topology") or {}).get("instances") or []):
                if isinstance(inst, dict):
                    zone_summary.append(
                        f"{res_type[:2]}:{inst.get('zone','?')}:{inst.get('instance_name','?')}"
                        f"={inst.get('service_version','?')}"
                        f"({'maint' if inst.get('maintenance_mode') else ('up' if inst.get('service_running') and inst.get('healthy') else 'starting')})"
                    )
            if res_type == "elasticsearch":
                ftype, err_text = _format_attempt_error(att)
                failed_sid = ""
                instance_reverted = False
                for step in att.get("plan_attempt_log") or []:
                    if not isinstance(step, dict):
                        continue
                    sid = step.get("step_id", "")
                    st = str(step.get("status") or "").lower()
                    stg = str(step.get("stage") or "").lower()
                    if sid == "rollback-clean-up" and st in ("success", "completed"):
                        instance_reverted = True
                    for il in step.get("info_log") or []:
                        if isinstance(il, dict) and "finished rollback for instances" in str(il.get("message") or "").lower():
                            instance_reverted = True
                    if st in ("error", "failed") or step.get("failed") is True:
                        if not failed_sid or failed_sid == "plan-completed":
                            failed_sid = sid
                    elif sid != "plan-completed" and st == "pending" and stg == "in_progress" and (err_text or ftype):
                        failed_sid = sid
                es_attempt = {
                    "attempt_id": att.get("plan_attempt_id"),
                    "in_pending": bool(pend),
                    "plan_info_healthy": bool(pi.get("healthy", False)),
                    "es_info_healthy": bool(info.get("healthy", False)),
                    "started_at": att.get("attempt_start_time"),
                    "ended_at": att.get("attempt_end_time"),
                    "failed_step_id": failed_sid,
                    "failure_type": ftype,
                    "error": err_text,
                    "instance_reverted": instance_reverted,
                }

    zone_summary.sort()
    current_running = [
        f"{s['resource']}:{s['step_id']}({s['stage'] or s['status']})"
        for s in active_steps
        if s["status"] in ("in_progress", "pending", "running") or s["stage"] in ("starting", "in_progress")
    ]
    out = {
        "overall_healthy": overall_healthy,
        "any_pending": any_pending,
        "running_steps": current_running,
        "all_steps": active_steps,
        "zones": zone_summary,
        "es_attempt": es_attempt,
    }
    print(json.dumps(out))


def print_steps(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        d = json.load(f)
    for rt in ("elasticsearch", "kibana"):
        for r in (d.get("resources") or {}).get(rt) or []:
            pi = (r.get("info") or {}).get("plan_info") or {}
            att = pi.get("pending") or pi.get("current") or {}
            steps = [
                f"{s.get('step_id')}({s.get('status')},{s.get('duration_in_millis')}ms)"
                for s in (att.get("plan_attempt_log") or [])
                if isinstance(s, dict)
            ]
            print(f"[{rt} steps ({len(steps)})]: " + ", ".join(steps))


def extract_fail_step(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    latest_step = ""
    error_msg = ""
    healthy = True
    pending = False
    for res in dep.get("resources", {}).get("elasticsearch", []):
        plan_info = res.get("info", {}).get("plan_info", {})
        if not plan_info.get("healthy", False):
            healthy = False
        att = plan_info.get("pending")
        if att:
            pending = True
        else:
            att = plan_info.get("current") or {}
        for step in reversed(att.get("plan_attempt_log") or []):
            if step.get("status") in ["in_progress", "pending"] and step.get("step_id") != "plan-completed":
                latest_step = step.get("step_id", "")
                break
            if step.get("status") == "error":
                latest_step = step.get("step_id", "")
                break
        _, error_msg = _format_attempt_error(att)
    print(f"{latest_step}|{healthy}|{pending}|{error_msg}")


def extract_step(args):
    with open(args.infile, "r", encoding="utf-8") as f:
        dep = json.load(f)
    latest_step = ""
    error_msg = ""
    healthy = True
    pending = False
    for res_type in ["elasticsearch", "kibana", "integrations_server", "enterprise_search", "apm"]:
        for res in dep.get("resources", {}).get(res_type, []):
            info = res.get("info", {})
            plan_info = info.get("plan_info", {})
            if not info.get("healthy", False) or not plan_info.get("healthy", False):
                healthy = False
            if plan_info.get("pending"):
                pending = True
                log = plan_info["pending"].get("plan_attempt_log", [])
                for step in reversed(log):
                    if step.get("status") in ["in_progress", "pending"]:
                        latest_step = f"{res_type}:{step.get('step_id', '')}"
                        break
                    if step.get("status") == "error":
                        _, error_msg = _format_attempt_error(plan_info["pending"])
                        latest_step = f"{res_type}:{step.get('step_id', '')}"
                        break
            if not error_msg and plan_info.get("current") and plan_info["current"].get("error"):
                _, error_msg = _format_attempt_error(plan_info["current"])
    print(f"{latest_step}|{healthy}|{pending}|{error_msg}")


def get_versions(_args):
    try:
        d = json.load(sys.stdin)
        es_ver = "unknown"
        kb_ver = "unknown"
        for res in d.get("resources", {}).get("elasticsearch", []):
            info = res.get("info", {})
            insts = (info.get("topology") or {}).get("instances") or []
            running = [i.get("service_version") for i in insts if i.get("service_running") and i.get("service_version")]
            es_ver = (
                running[0]
                if running
                else info.get("plan_info", {}).get("current", {}).get("plan", {}).get("elasticsearch", {}).get("version", "unknown")
            )
            break
        for res in d.get("resources", {}).get("kibana", []):
            info = res.get("info", {})
            insts = (info.get("topology") or {}).get("instances") or []
            running = [i.get("service_version") for i in insts if i.get("service_running") and i.get("service_version")]
            kb_ver = (
                running[0]
                if running
                else info.get("plan_info", {}).get("current", {}).get("plan", {}).get("kibana", {}).get("version", "unknown")
            )
            break
        print(f"{es_ver}|{kb_ver}")
    except Exception:
        print("unknown|unknown")


def extract_endpoint(_args):
    try:
        d = json.load(sys.stdin)
        for res in d.get("resources", {}).get("elasticsearch", []):
            print(res.get("info", {}).get("metadata", {}).get("endpoint", ""))
            return
    except Exception:
        pass
    print("")


def get_zone_count(_args):
    try:
        d = json.load(sys.stdin)
        hz = 0
        for z in d.get("zones", []):
            zf = sum(
                (a.get("capacity", {}).get("memory", {}).get("total", 0) - a.get("capacity", {}).get("memory", {}).get("used", 0))
                for a in z.get("allocators", [])
                if a.get("status", {}).get("connected")
                and a.get("status", {}).get("healthy")
                and not a.get("status", {}).get("maintenance_mode")
            )
            if zf >= 1024:
                hz += 1
        print(min(hz, 3) if hz > 0 else 1)
    except Exception:
        print(1)


def check_pending_now(_args):
    try:
        d = json.load(sys.stdin)
        for res_type in ("elasticsearch", "kibana"):
            for res in d.get("resources", {}).get(res_type, []):
                if res.get("info", {}).get("plan_info", {}).get("pending"):
                    print("True")
                    return
    except Exception:
        pass
    print("False")


def needs_plan_recovery(_args):
    """Print True if deployment plan_info is unhealthy or holds a failed plan."""
    try:
        d = json.load(sys.stdin)
        if not d.get("healthy", True):
            print("True")
            return
        for res_type in ("elasticsearch", "kibana"):
            for res in d.get("resources", {}).get(res_type, []):
                info = res.get("info", {})
                pi = info.get("plan_info", {})
                if not info.get("healthy", True) or not pi.get("healthy", True):
                    print("True")
                    return
                cur = pi.get("current") or {}
                if cur.get("error") or cur.get("healthy") is False:
                    print("True")
                    return
                es_yaml = (((cur.get("plan") or {}).get("elasticsearch") or {}).get("user_settings_yaml")) or ""
                if "this.setting.does.not.exist" in es_yaml:
                    print("True")
                    return
    except Exception:
        pass
    print("False")


def es_check_auth(args):
    """Check GET /_cluster/health using credentials read from file (never on argv)."""
    pw_path = Path(args.password_file)
    try:
        pw = pw_path.read_text(encoding="utf-8").strip()
    except OSError:
        print("000")
        return
    if not pw:
        print("000")
        return

    parsed = urlparse(args.url if "://" in args.url else f"https://{args.url}")
    scheme = (parsed.scheme or "https").lower()
    host = parsed.hostname or ""
    port = parsed.port or (9243 if scheme == "https" else 9200)
    base_path = parsed.path.rstrip("/")
    if not host:
        print("000")
        return

    token = base64.b64encode(f"{args.user}:{pw}".encode("utf-8")).decode("ascii")
    headers = {"Authorization": f"Basic {token}", "Accept": "application/json", "Connection": "close"}
    conn = None
    try:
        if scheme == "https":
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            conn = http.client.HTTPSConnection(host, port, timeout=5.0, context=ctx)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=5.0)
        conn.request("GET", f"{base_path}/_cluster/health", headers=headers)
        resp = conn.getresponse()
        _ = resp.read()
        print(str(resp.status))
    except Exception:
        print("000")
    finally:
        if conn is not None:
            try:
                conn.close()
            except OSError:
                pass


def app_status(args):
    """Print credential-free status summary for the local ECE search-demo app."""
    gen_dir = Path(args.gen_dir)
    pid = (args.running_pid or "").strip()
    health = (args.health or "").strip()
    app_url = (args.app_url or "").strip()

    mode_file = gen_dir / "traffic.mode"
    stats_file = gen_dir / "traffic.stats"

    mode = ""
    if args.live_mode:
        mode = args.live_mode.strip()
    if not mode and mode_file.is_file():
        try:
            raw_m = mode_file.read_text(encoding="utf-8", errors="replace").strip().lower()
            if raw_m:
                mode = raw_m
        except OSError:
            pass

    stats = {}
    if stats_file.is_file():
        try:
            loaded = json.loads(stats_file.read_text(encoding="utf-8", errors="replace"))
            if isinstance(loaded, dict):
                stats = loaded
        except Exception:
            stats = {}

    if not mode and isinstance(stats.get("mode"), str):
        mode = stats["mode"]
    if not mode:
        mode = "none"

    if pid:
        h_label = health if health else "unknown"
        print(f"Search App: running (PID {pid}, {h_label})")
    else:
        print("Search App: stopped")
    print(f"App URL: {app_url}")
    print(f"App Mode: {mode}")
    if stats:
        r_ok = int(stats.get("reads_ok", 0))
        r_err = int(stats.get("reads_err", 0))
        w_ok = int(stats.get("writes_ok", 0))
        w_err = int(stats.get("writes_err", 0))
        print(f"App Requests: reads {r_ok} ok / {r_err} err, writes {w_ok} ok / {w_err} err")
    else:
        print("App Requests: none")


def allowed_versions(args):
    try:
        d = json.load(sys.stdin)
        versions = {}
        for v in d.get("stacks", []):
            versions[v["version"]] = v.get("upgradable_to", [])
        if args.version in versions:
            print(",".join(versions[args.version]))
        else:
            print("")
    except Exception:
        print("")


def main():
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="cmd")

    p = subparsers.add_parser("find-deployment")
    p.add_argument("--name", default="")
    p.add_argument("--explicit", default="")

    p = subparsers.add_parser("status-summary")
    p.add_argument("infile")
    p.add_argument("--listing", default="")

    subparsers.add_parser("clean-list")
    subparsers.add_parser("app-report")
    subparsers.add_parser("rollback-list")
    subparsers.add_parser("needs-plan-recovery")

    p = subparsers.add_parser("fail-plan")
    p.add_argument("infile")
    p.add_argument("outfile")

    p = subparsers.add_parser("clean-plan")
    p.add_argument("infile")
    p.add_argument("outfile")

    p = subparsers.add_parser("inspect-plan")
    p.add_argument("infile")

    p = subparsers.add_parser("print-steps")
    p.add_argument("infile")

    p = subparsers.add_parser("extract-fail-step")
    p.add_argument("infile")

    p = subparsers.add_parser("modify-plan")
    p.add_argument("infile")
    p.add_argument("version")
    p.add_argument("outfile")

    p = subparsers.add_parser("extract-step")
    p.add_argument("infile")

    subparsers.add_parser("get-versions")
    subparsers.add_parser("extract-endpoint")
    subparsers.add_parser("check-pending-now")
    subparsers.add_parser("get-zone-count")

    p = subparsers.add_parser("allowed-versions")
    p.add_argument("version")

    p = subparsers.add_parser("es-check-auth")
    p.add_argument("--url", required=True)
    p.add_argument("--password-file", required=True)
    p.add_argument("--user", default="elastic")

    p = subparsers.add_parser("app-status")
    p.add_argument("--gen-dir", required=True)
    p.add_argument("--app-url", required=True)
    p.add_argument("--running-pid", default="")
    p.add_argument("--health", default="")
    p.add_argument("--live-mode", default="")

    args = parser.parse_args()
    dispatch = {
        "find-deployment": find_deployment,
        "status-summary": status_summary,
        "clean-list": clean_list,
        "app-report": app_report,
        "rollback-list": rollback_list,
        "needs-plan-recovery": needs_plan_recovery,
        "fail-plan": fail_plan,
        "clean-plan": clean_plan,
        "inspect-plan": inspect_plan,
        "print-steps": print_steps,
        "extract-fail-step": extract_fail_step,
        "modify-plan": modify_plan,
        "extract-step": extract_step,
        "get-versions": get_versions,
        "extract-endpoint": extract_endpoint,
        "check-pending-now": check_pending_now,
        "get-zone-count": get_zone_count,
        "allowed-versions": allowed_versions,
        "es-check-auth": es_check_auth,
        "app-status": app_status,
    }
    fn = dispatch.get(args.cmd)
    if fn is not None:
        fn(args)


if __name__ == "__main__":
    main()
