#!/usr/bin/env python3
"""Writes the "Homelab status" panel for the Homarr board.

Run every 2 minutes by homelab-status.timer. It writes a small static page to WWW, served on
:8099 by homelab-status-web.service and shown in Homarr as an iframe. It covers what no Homarr
widget shows: backup age, throttling, disk health, free space, stopped containers, VPN path.

Green = fine, amber = look when convenient, red = act now.
"""
import html
import json
import os
import shutil
import subprocess
import time
import urllib.request
from datetime import datetime

WWW = os.environ.get("WWW", "/var/lib/homelab-status/www")
BACKUPS = os.environ.get("BACKUP_DIR", "/mnt/backup")
DATA = os.environ.get("DATA_DIR", "/srv/data")
NTFY = os.environ.get("NTFY_LOCAL", "http://127.0.0.1:8083")
SCRUTINY = os.environ.get("SCRUTINY_URL", "http://127.0.0.1:8086")
UPDATES = os.environ.get("NTFY_TOPIC", "homelab-updates")
# Space-separated names of containers you keep stopped on purpose.
STOPPED_ON_PURPOSE = frozenset(os.environ.get("STOPPED_ON_PURPOSE", "").split())
G, A, R = "🟢", "🟡", "🔴"
now = time.time()


def esc(v):
    return html.escape(str(v), quote=True)


def sh(*cmd, timeout=45):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout.strip()
    except Exception:
        return ""


def ago(ts):
    s = max(0, now - ts)
    if s < 60:
        return "just now"
    if s < 3600:
        return f"{int(s // 60)} min ago"
    if s < 172800:
        return f"{int(s // 3600)} h ago"
    return f"{int(s // 86400)} days ago"


def gb(n):
    return f"{n / 1e9:.0f} GB" if n >= 1e10 else f"{n / 1e9:.1f} GB"


def get_json(url):
    with urllib.request.urlopen(url, timeout=8) as r:
        return json.load(r)


def ntfy(topic, since):
    try:
        with urllib.request.urlopen(f"{NTFY}/{topic}/json?poll=1&since={since}", timeout=8) as r:
            return [m for m in (json.loads(l) for l in r.read().decode().splitlines() if l.strip())
                    if m.get("event") == "message"]
    except Exception:
        return None


rows = []  # (dot, label, html_text)

ps_out = sh("docker", "ps", "-a", "--format", "{{.Names}}\t{{.State}}\t{{.Status}}")
containers = {}
for line in ps_out.splitlines():
    cols = line.split("\t")
    if len(cols) == 3:
        containers[cols[0]] = (cols[1].lower(), cols[2].lower())

# --- Backup: newest nightly archive + DB snapshot service
if "docker-volume-backup" in containers:
    on_disk = os.path.ismount(BACKUPS)
    try:
        arcs = [os.path.join(BACKUPS, f) for f in os.listdir(BACKUPS)
                if f.startswith("homelab-") and f.endswith(".tar.gz")]
    except OSError:
        arcs = []
    where = "" if on_disk else " · <strong>not on a separate drive</strong>"
    snap = sh("systemctl", "show", "homelab-db-snapshot.service", "-p", "Result", "--value", timeout=10)
    if not arcs:
        rows.append((A, "Backup", "no archive yet (runs at 03:30)" + where))
    else:
        p = max(arcs, key=os.path.getmtime)
        age = now - os.path.getmtime(p)
        dot = G if age < 26 * 3600 else (A if age < 50 * 3600 else R)
        if dot == G and not on_disk:
            dot = A
        snap_txt = ""
        if snap not in ("success", ""):
            dot, snap_txt = R, f" · DB snapshot <strong>{esc(snap)}</strong>"
        rows.append((dot, "Backup", f"{ago(now - age)} · {os.path.getsize(p) / 1e6:.0f} MB{snap_txt}{where}"))

# --- Pi: temperature, throttling / undervoltage, uptime
try:
    with open("/sys/class/thermal/thermal_zone0/temp", encoding="utf-8") as fh:
        temp = int(fh.read().strip()) / 1000
except Exception:
    temp = None
thr = sh("vcgencmd", "get_throttled", timeout=10).partition("=")[2]
try:
    t = int(thr, 16)
except ValueError:
    t = None
try:
    with open("/proc/uptime", encoding="utf-8") as fh:
        up = float(fh.read().split()[0])
    up_txt = f"up {int(up // 86400)} d" if up > 86400 else f"up {int(up // 3600)} h"
except Exception:
    up_txt = "uptime ?"
if t is None:
    dot, ttxt = A, "throttle unknown"
elif t & 0xF:
    dot, ttxt = R, "<strong>under-voltage now</strong>" if t & 1 else "<strong>throttling now</strong>"
elif t & 0xF0000:
    dot, ttxt = A, ("under-voltage" if t & 0x10000 else "throttled") + " since boot"
else:
    dot, ttxt = G, "no throttling"
if temp is not None and temp >= 80:
    dot = R
elif temp is not None and temp >= 70 and dot == G:
    dot = A
pi_txt = f"{temp:.0f} °C · {ttxt} · {esc(up_txt)}" if temp is not None else f"{ttxt} · {esc(up_txt)}"
rows.append((dot, "Pi", pi_txt))

# --- Disk health, from Scrutiny
if "scrutiny" in containers:
    try:
        disks = [d for d in get_json(SCRUTINY + "/api/summary")["data"]["summary"].values()
                 if not d["device"].get("archived")]
        failed = [d["device"].get("model_name") or "disk" for d in disks if d["device"].get("device_status")]
        temps = [d["smart"]["temp"] for d in disks if (d.get("smart") or {}).get("temp")]
        hot = f" · hottest {max(temps)} °C" if temps else ""
        if not disks:
            rows.append((A, "Disks", "Scrutiny has no readings yet"))
        elif failed:
            rows.append((R, "Disks", f"<strong>check {esc(', '.join(failed))}</strong> in Scrutiny{hot}"))
        else:
            rows.append((G, "Disks", f"{len(disks)} healthy{hot}"))
    except Exception:
        rows.append((A, "Disks", "Scrutiny did not answer"))

# --- Free space (paths on the same filesystem are shown once)
parts, seen, worst_fs = [], set(), G
for name, path in (("System", "/"), ("Data", DATA), ("Backup", BACKUPS)):
    try:
        dev = os.stat(path).st_dev
        u = shutil.disk_usage(path)
    except OSError:
        continue
    if dev in seen:
        continue
    seen.add(dev)
    ratio = u.free / u.total if u.total else 0
    parts.append(f"{name} {gb(u.free)}")
    worst_fs = R if ratio < 0.05 else (A if ratio < 0.15 and worst_fs != R else worst_fs)
rows.append((worst_fs, "Free", " · ".join(parts)))

# --- Containers
if not containers:
    rows.append((A, "Docker", "docker did not answer"))
else:
    up = [n for n, (state, _) in containers.items() if state == "running"]
    down = [n for n, (state, _) in containers.items() if state != "running" and n not in STOPPED_ON_PURPOSE]
    sick = [n for n in up if "(unhealthy)" in containers[n][1]]
    count = f"{len(up)}/{len(containers)} up"
    if down:
        rows.append((R, "Docker", f"{count} · <strong>down: {esc(', '.join(down[:4]))}</strong>"))
    elif sick:
        rows.append((A, "Docker", f"{count} · unhealthy: <strong>{esc(', '.join(sick[:4]))}</strong>"))
    else:
        rows.append((G, "Docker", count))

# --- Tailscale, if installed
if shutil.which("tailscale"):
    try:
        ts = json.loads(sh("tailscale", "status", "--json"))
        peers = list((ts.get("Peer") or {}).values())
        on = sum(1 for p in peers if p.get("Online"))
        ok = ts.get("BackendState") == "Running"
        rows.append((G if ok else R, "Tailscale", f"{on}/{len(peers)} devices online" if ok
                     else f"<strong>{esc(ts.get('BackendState', 'down'))}</strong>"))
    except Exception:
        rows.append((A, "Tailscale", "no answer from tailscaled"))

# --- VPN path for qBittorrent
if "qbittorrent" in containers:
    nm = sh("docker", "inspect", "-f", "{{.HostConfig.NetworkMode}}", "qbittorrent", timeout=10)
    if nm.startswith("container:"):
        healthy = "(healthy)" in containers.get("gluetun", ("", ""))[1]
        rows.append((G if healthy else R, "VPN", "qBittorrent via gluetun" + ("" if healthy else " <strong>(not healthy)</strong>")))
    else:
        rows.append((R, "VPN", "qBittorrent is <strong>not</strong> behind the VPN"))

# --- Updates and alerts, from ntfy's cache
if "ntfy" in containers:
    upd = ntfy(UPDATES, "48h")
    if upd is None:
        rows.append((A, "Updates", "ntfy unreachable"))
    else:
        rows.append((A if upd else G, "Updates", f"{len(upd)} image notice(s) in 48 h" if upd else "none in 48 h"))
    al = ntfy("homelab-alerts", "24h")
    if al is not None:
        rows.append((A if al else G, "Alerts", f"{len(al)} in 24 h · last {ago(al[-1]['time'])}" if al else "none in 24 h"))

CLS = {G: "ok", A: "warn", R: "bad"}
BADGE = {G: "OK", A: "WARN", R: "ALERT"}
n_ok = sum(1 for d, _, _ in rows if d == G)
n_warn = sum(1 for d, _, _ in rows if d == A)
n_bad = sum(1 for d, _, _ in rows if d == R)
worst = R if n_bad else (A if n_warn else G)
head = {G: "All good", A: "Needs a look", R: "Action needed"}[worst]
pills = []
if n_bad:
    pills.append(f'<span class="pill bad-p">{n_bad} alert</span>')
if n_warn:
    pills.append(f'<span class="pill warn-p">{n_warn} warn</span>')
pills.append(f'<span class="pill ok-p">{n_ok} ok</span>')

body = "".join(
    f'<div class="r"><span class="d {CLS[d]}" title="{BADGE[d]}"></span>'
    f'<b class="k">{esc(l)}</b><span class="t">{t}</span></div>'
    for d, l, t in rows
)
stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
page = f"""<!doctype html><html lang="en"><head><meta charset="utf-8"><meta http-equiv="refresh" content="60">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Homelab status</title><style>
:root{{color-scheme:dark}} /* must match Homarr's, or the iframe paints an opaque white canvas */
*{{box-sizing:border-box}}
html,body{{margin:0;padding:0;background:transparent;color:#c9cdd4;font:12.5px/1.38 Inter,system-ui,-apple-system,"Segoe UI",sans-serif;overflow-x:hidden}}
body{{padding:4px 6px 6px}}
.hdr{{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;margin:0 0 7px;padding-bottom:6px;border-bottom:1px solid rgba(255,255,255,.08)}}
.title{{display:flex;align-items:center;gap:8px;font-size:13.5px;font-weight:700;color:#e8eaed;margin:0}}
.title .d{{width:9px;height:9px;transform:none}}
.pills{{display:flex;align-items:center;gap:4px;flex-wrap:wrap}}
.pill{{font-size:10.5px;font-weight:600;padding:1px 7px;border-radius:999px;border:1px solid rgba(255,255,255,.08);white-space:nowrap}}
.ok-p{{background:rgba(64,192,87,.14);color:#69db7c;border-color:rgba(64,192,87,.32)}}
.warn-p{{background:rgba(245,159,0,.16);color:#ffd43b;border-color:rgba(245,159,0,.35)}}
.bad-p{{background:rgba(250,82,82,.18);color:#ff8787;border-color:rgba(250,82,82,.42)}}
.rows{{display:flex;flex-direction:column}}
.r{{display:grid;grid-template-columns:10px 68px minmax(0,1fr);align-items:baseline;gap:6px;padding:3.5px 2px;border-bottom:1px solid rgba(255,255,255,.055)}}
.r:last-child{{border-bottom:0}}
.k{{color:#e8eaed;font-weight:600;white-space:nowrap}}
.t{{color:#aab0b8;min-width:0;overflow-wrap:anywhere}}
.t strong{{color:#ffd43b;font-weight:600}}
.d{{display:inline-block;width:8px;height:8px;border-radius:50%;transform:translateY(-1px)}}
.ok{{background:#40c057;box-shadow:0 0 0 2px rgba(64,192,87,.15)}}
.warn{{background:#f59f00;box-shadow:0 0 0 2px rgba(245,159,0,.18)}}
.bad{{background:#fa5252;box-shadow:0 0 6px rgba(250,82,82,.85)}}
.u{{margin-top:6px;padding-top:4px;border-top:1px solid rgba(255,255,255,.06);font-size:11px;color:#78808a;display:flex;justify-content:space-between;gap:8px;flex-wrap:wrap}}
</style></head><body>
<div class="hdr"><h1 class="title"><span class="d {CLS[worst]}"></span>{esc(head)}</h1><div class="pills">{"".join(pills)}</div></div>
<div class="rows">{body}</div>
<div class="u"><span>Updated {esc(stamp)}</span><span>refreshes 60 s · checks 2 min</span></div>
</body></html>"""
os.makedirs(WWW, exist_ok=True)


def publish(name, text):
    tmp = os.path.join(WWW, "." + name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(WWW, name))


publish("index.html", page)
# Feed for alerts.html, served from the same origin (a cross-port fetch to ntfy is not
# guaranteed to work inside Homarr's iframe). Keep only what the page renders.
feed = []
for topic in ("homelab-alerts", "homelab-backup", UPDATES):
    for m in ntfy(topic, "48h") or []:
        feed.append({k: m.get(k) for k in ("id", "time", "topic", "title", "message", "priority")})
feed.sort(key=lambda m: m["time"], reverse=True)
publish("alerts.json", json.dumps({"updated": int(now), "messages": feed[:80]}, ensure_ascii=False))
print("\n".join(f"{d} {l}: {t}" for d, l, t in rows))
