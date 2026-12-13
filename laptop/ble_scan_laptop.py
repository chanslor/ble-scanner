#!/chanslor/mdc/IOT/ble-scanner/laptop/.venv/bin/python
"""
ble_scan_laptop.py - the BLE Security Scanner, run from the laptop's own Bluetooth radio.

Follows the same rules as ble-scanner.ino on the ESP32-3248S035C so the two can
be compared: a 5 s active scan every 10 s, a device dropped after 60 s unseen,
"new" for its first 5 minutes, at most 50 devices tracked (weakest removed),
the same device-type and manufacturer detection, a whitelist, and one CSV line
per newly tracked device in the same column layout and in UTC.

  ./ble_scan_laptop.py                     scan until Ctrl-C
  ./ble_scan_laptop.py --minutes 10        scan for ten minutes, then stop
  ./ble_scan_laptop.py --compare BOARD.csv [LAPTOP.csv]
                                           compare a board log with a laptop log

Scope: read-only on the air (listens and sends scan requests, never connects).
Writes only its own log under ./logs/.
"""

import argparse
import asyncio
import csv
import hashlib
import json
import os
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

VERSION = "1.0.0"

# Same values as the #defines in ble-scanner.ino
SCAN_DURATION = 5            # seconds per scan cycle
SCAN_INTERVAL = 10           # seconds between scans
DEVICE_TIMEOUT = 60          # seconds before a device is removed
NEW_DEVICE_THRESHOLD = 300   # seconds a device is shown as "new"
MAX_TRACKED_DEVICES = 50

HERE = Path(__file__).resolve().parent
CSV_HEADER = ["timestamp", "mac", "name", "rssi", "device_type", "status", "manufacturer"]

# ---------------------------------------------------------------- colour
USE_COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ


def c(code, text):
    return f"\033[{code}m{text}\033[0m" if USE_COLOR else str(text)


def sky(t):    return c("38;5;117", t)
def green(t):  return c("32", t)
def yellow(t): return c("33", t)
def red(t):    return c("31", t)
def bold(t):   return c("1", t)


RULE = "=" * 78


def audit_header(title, scope):
    sha = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    print(bold(RULE))
    print(sky(f"  {title}"))
    print(bold(RULE))
    print(f"  {sky('Run')}       {datetime.now().astimezone().strftime('%Y-%m-%d %H:%M:%S %Z')}")
    print(f"  {sky('Run from')}  {socket.gethostname()} as {os.environ.get('USER', '?')}")
    print(f"  {sky('Tool')}      {Path(__file__).name} {VERSION}  sha256 {sha}")
    print(f"  {sky('Scope')}     {scope}")
    print(bold(RULE))


# ---------------------------------------------------------------- detection (mirrors the sketch)
MFG_NAMES = {
    0x004C: "Apple", 0x0075: "Samsung", 0x00E0: "Google", 0x0006: "Microsoft",
    0x0477: "Tile", 0x0157: "Huawei", 0x0310: "Xiaomi", 0x0059: "Nordic", 0x004F: "Sony",
}
APPLE_TYPES = {0x02: "iBeacon", 0x05: "AirDrop", 0x07: "AirPods", 0x09: "AirPlay", 0x10: "AirTag"}
UUID_TYPES = [("180d", "Wearable"), ("180f", "BLE Device"), ("1812", "HID"), ("1803", "Beacon"), ("fe9f", "Phone")]
NAME_TYPES = [
    ("airpods", "Audio"), ("galaxy buds", "Audio"), ("beats", "Audio"), ("jbl", "Audio"), ("bose", "Audio"),
    ("fitbit", "Wearable"), ("watch", "Wearable"), ("band", "Wearable"), ("beacon", "Beacon"),
    ("tile", "Tracker"), ("airtag", "Tracker"), ("iphone", "Phone"), ("galaxy", "Phone"), ("pixel", "Phone"),
]


def first_mfg(adv):
    """(company id, payload) of the first manufacturer record, as the board reads it."""
    for company, payload in adv.manufacturer_data.items():
        return company, bytes(payload)
    return None, b""


def detect_type(adv, name):
    company, payload = first_mfg(adv)
    if company is not None:
        if company == 0x004C:
            return APPLE_TYPES.get(payload[0], "Apple") if payload else "Apple"
        for cid, label in ((0x0075, "Samsung"), (0x00E0, "Google"), (0x0006, "Microsoft"), (0x0477, "Tile")):
            if company == cid:
                return label
    if adv.service_uuids:
        u = adv.service_uuids[0].lower()
        short = u[4:8] if u.endswith("-0000-1000-8000-00805f9b34fb") else u
        for frag, label in UUID_TYPES:
            if frag in short:
                return label
    low = (name or "").lower()
    for frag, label in NAME_TYPES:
        if frag in low:
            return label
    return "Unknown"


def detect_manufacturer(adv):
    company, _ = first_mfg(adv)
    return MFG_NAMES.get(company, "Unknown")


# ---------------------------------------------------------------- whitelist and log
def load_whitelist(path):
    if not path.exists():
        return set()
    data = json.loads(path.read_text())
    items = data.get("devices", data) if isinstance(data, dict) else data
    return {str(i["mac"] if isinstance(i, dict) else i).upper() for i in items}


def utc_now():
    return datetime.now(timezone.utc)


class Log:
    def __init__(self, directory):
        self.dir = directory
        self.dir.mkdir(parents=True, exist_ok=True)
        self.lines = 0

    def path(self):
        return self.dir / f"{utc_now():%Y-%m-%d}.csv"

    def write(self, dev):
        p = self.path()
        new = not p.exists()
        with p.open("a", newline="") as fh:
            if new:
                fh.write(",".join(CSV_HEADER) + "\n")
            status = "known" if dev["known"] else ("new" if dev["new"] else "unknown")
            fh.write(",".join([
                utc_now().strftime("%Y-%m-%dT%H:%M:%S"), dev["mac"], dev["name"].replace(",", ";"),
                str(dev["rssi"]), dev["type"], status, dev["manufacturer"],
            ]) + "\n")
        self.lines += 1


# ---------------------------------------------------------------- scanner
class Scanner:
    def __init__(self, whitelist, log, quiet):
        self.devices = {}          # mac -> dict, insertion order kept
        self.whitelist = whitelist
        self.log = log
        self.quiet = quiet
        self.alerts = 0
        self.total_seen = set()

    def on_advert(self, device, adv):
        if adv.rssi is None:
            return
        mac = device.address.upper()
        name = adv.local_name or "Unknown"
        dtype = detect_type(adv, adv.local_name)
        mfg = detect_manufacturer(adv)
        now = time.monotonic()
        d = self.devices.get(mac)
        if d:
            d["rssi"] = adv.rssi
            d["last"] = now
            if name != "Unknown" and d["name"] == "Unknown":
                d["name"] = name
            if dtype != "Unknown" and d["type"] == "Unknown":
                d["type"] = dtype
            if mfg != "Unknown" and d["manufacturer"] == "Unknown":
                d["manufacturer"] = mfg
            d["new"] = (now - d["first"]) < NEW_DEVICE_THRESHOLD
            return
        if len(self.devices) >= MAX_TRACKED_DEVICES:
            weakest = min(self.devices.values(), key=lambda x: x["rssi"])
            del self.devices[weakest["mac"]]
        d = dict(mac=mac, name=name, rssi=adv.rssi, type=dtype, manufacturer=mfg,
                 known=mac in self.whitelist, new=True, first=now, last=now)
        self.devices[mac] = d
        self.total_seen.add(mac)
        self.log.write(d)
        if not d["known"]:
            self.alerts += 1
            if not self.quiet:
                print(f"{red('ALERT')}: Unknown device {name} ({mac}) RSSI: {adv.rssi}")
        elif not self.quiet:
            print(f"{green('KNOWN')}: {name} ({mac}) RSSI: {adv.rssi}")

    def prune(self):
        now = time.monotonic()
        for mac in [m for m, d in self.devices.items() if now - d["last"] > DEVICE_TIMEOUT]:
            del self.devices[mac]

    def table(self):
        rows = sorted(self.devices.values(), key=lambda d: -d["rssi"])
        print(sky(f"  {'RSSI':>5}  {'MAC':17}  {'NAME':24} {'TYPE':10} {'MAKER':10} {'STATUS':8} SEEN"))
        now = time.monotonic()
        for d in rows:
            rssi = f"{d['rssi']:>5}"
            rssi = green(rssi) if d["rssi"] >= -60 else yellow(rssi) if d["rssi"] >= -80 else red(rssi)
            status = green("known   ") if d["known"] else yellow("new     ") if d["new"] else red("unknown ")
            age = int(now - d["first"])
            print(f"  {rssi}  {d['mac']:17}  {bold(d['name'][:24].ljust(24))} {d['type'][:10]:10} "
                  f"{d['manufacturer'][:10]:10} {status} {age // 60}m{age % 60:02d}s")


async def run(args):
    from bleak import BleakScanner

    whitelist = load_whitelist(Path(args.whitelist))
    log = Log(Path(args.log_dir))
    sc = Scanner(whitelist, log, args.quiet)

    audit_header("BLE Security Scanner - laptop edition",
                 "read-only on the air (active scan, never connects); writes its own log only")
    print(f"  {sky('Rules')}     {SCAN_DURATION} s scan every {SCAN_INTERVAL} s, drop after {DEVICE_TIMEOUT} s, "
          f"max {MAX_TRACKED_DEVICES} tracked (same as the board)")
    print(f"  {sky('Whitelist')} {len(whitelist)} devices from {args.whitelist}")
    print(f"  {sky('Log')}       {log.path()} (UTC, same columns as the board)")
    print(bold(RULE))

    deadline = time.monotonic() + args.minutes * 60 if args.minutes else None
    cycle = 0
    try:
        while deadline is None or time.monotonic() < deadline:
            cycle += 1
            async with BleakScanner(detection_callback=sc.on_advert, scanning_mode="active"):
                await asyncio.sleep(SCAN_DURATION)
            sc.prune()
            print(sky(f"\nScan {cycle} complete at {utc_now():%H:%M:%S} UTC. Tracking {len(sc.devices)} devices "
                      f"({len(sc.total_seen)} distinct so far, {log.lines} log lines)"))
            if not args.quiet:
                sc.table()
            await asyncio.sleep(SCAN_INTERVAL)
    except (KeyboardInterrupt, asyncio.CancelledError):
        pass
    print(bold(RULE))
    print(f"  Scans {cycle}, distinct devices {len(sc.total_seen)}, alerts {sc.alerts}, log lines {log.lines}")
    print(f"  Log: {log.path()}")
    return 0


# ---------------------------------------------------------------- compare
def read_log(path):
    """mac -> dict(name, rssi list, first/last timestamp, type, manufacturer, lines)."""
    out = {}
    with open(path, newline="") as fh:
        for row in csv.DictReader(fh):
            mac = (row.get("mac") or "").upper()
            if not mac:
                continue
            try:
                ts = datetime.strptime(row["timestamp"], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
            except (ValueError, KeyError):
                ts = None          # the board logs uptime in ms before its clock has synced
            try:
                rssi = int(row["rssi"])
            except (ValueError, KeyError, TypeError):
                continue
            d = out.setdefault(mac, dict(mac=mac, name="Unknown", rssi=[], first=ts, last=ts, type="Unknown",
                                         manufacturer="Unknown", lines=0))
            d["rssi"].append(rssi)
            d["lines"] += 1
            if row.get("name") and row["name"] != "Unknown":
                d["name"] = row["name"]
            if row.get("device_type") and row["device_type"] != "Unknown":
                d["type"] = row["device_type"]
            if row.get("manufacturer") and row["manufacturer"] != "Unknown":
                d["manufacturer"] = row["manufacturer"]
            if ts:
                d["first"] = min(d["first"], ts) if d["first"] else ts
                d["last"] = max(d["last"], ts) if d["last"] else ts
    return out


def window(devs):
    stamps = [t for d in devs.values() for t in (d["first"], d["last"]) if t]
    return (min(stamps), max(stamps)) if stamps else (None, None)


def compare(board_csv, laptop_csv, all_time):
    audit_header("BLE Security Scanner - board vs laptop", "read-only (reads two CSV logs)")
    board, laptop = read_log(board_csv), read_log(laptop_csv)
    b0, b1 = window(board)
    l0, l1 = window(laptop)
    print(f"  {sky('Board')}     {board_csv}: {len(board)} devices, {b0} to {b1}")
    print(f"  {sky('Laptop')}    {laptop_csv}: {len(laptop)} devices, {l0} to {l1}")

    if not all_time and b0 and l0:
        lo, hi = max(b0, l0), min(b1, l1)
        if lo > hi:
            print(red("  The two logs do not overlap in time; nothing to compare. Use --all-time to compare anyway."))
            return 1

        def clip(devs):
            return {m: d for m, d in devs.items() if d["first"] and d["first"] <= hi and d["last"] >= lo}
        board, laptop = clip(board), clip(laptop)
        print(f"  {sky('Window')}    {lo} to {hi} (overlap only; --all-time for everything)")
    print(bold(RULE))

    both = sorted(set(board) & set(laptop), key=lambda m: -max(board[m]["rssi"]))
    only_b = sorted(set(board) - set(laptop), key=lambda m: -max(board[m]["rssi"]))
    only_l = sorted(set(laptop) - set(board), key=lambda m: -max(laptop[m]["rssi"]))

    def best_name(*ds):
        for d in ds:
            if d["name"] != "Unknown":
                return d["name"]
        return "Unknown"

    print(green(f"\nSeen by both: {len(both)}"))
    print(sky(f"  {'MAC':17}  {'NAME':24} {'BOARD':>6} {'LAPTOP':>6} {'DIFF':>5}  TYPE (board / laptop)"))
    diffs = []
    for m in both:
        b, l = board[m], laptop[m]
        rb, rl = max(b["rssi"]), max(l["rssi"])
        diffs.append(rl - rb)
        types = b["type"] if b["type"] == l["type"] else yellow(f"{b['type']} / {l['type']}")
        print(f"  {m:17}  {bold(best_name(b, l)[:24].ljust(24))} {rb:>6} {rl:>6} {rl - rb:>+5}  {types}")
    for title, macs, src in ((f"Board only: {len(only_b)}", only_b, board), (f"Laptop only: {len(only_l)}", only_l, laptop)):
        print(yellow(f"\n{title}"))
        print(sky(f"  {'MAC':17}  {'NAME':24} {'RSSI':>6}  {'TYPE':10} MAKER"))
        for m in macs:
            d = src[m]
            print(f"  {m:17}  {bold(d['name'][:24].ljust(24))} {max(d['rssi']):>6}  {d['type'][:10]:10} {d['manufacturer']}")

    print(bold("\n" + RULE))
    total = len(both) + len(only_b) + len(only_l)
    print(f"  Devices in all: {total}   both: {len(both)}   board only: {len(only_b)}   laptop only: {len(only_l)}")
    if diffs:
        print(f"  Laptop RSSI minus board RSSI on shared devices: average {sum(diffs) / len(diffs):+.1f} dB "
              f"(range {min(diffs):+d} to {max(diffs):+d})")
    weak_b = sum(1 for m in only_b if max(board[m]["rssi"]) < -85)
    weak_l = sum(1 for m in only_l if max(laptop[m]["rssi"]) < -85)
    print(f"  Weaker than -85 dBm among the one-sided devices: board {weak_b} of {len(only_b)}, laptop {weak_l} of {len(only_l)}")
    return 0


def main():
    global USE_COLOR
    ap = argparse.ArgumentParser(description="BLE Security Scanner on the laptop radio, comparable with the ESP32 board.")
    ap.add_argument("--version", action="version", version=f"%(prog)s {VERSION}")
    ap.add_argument("--minutes", type=float, default=0, help="stop after this many minutes (default: run until Ctrl-C)")
    ap.add_argument("--whitelist", default=str(HERE / "whitelist.json"), help="JSON list of trusted MACs")
    ap.add_argument("--log-dir", default=str(HERE / "logs"), help="directory for the daily CSV log")
    ap.add_argument("--quiet", action="store_true", help="one summary line per scan, no table or alerts")
    ap.add_argument("--no-color", action="store_true", help="plain text")
    ap.add_argument("--compare", nargs="+", metavar="CSV", help="BOARD.csv [LAPTOP.csv]: compare two logs and exit")
    ap.add_argument("--all-time", action="store_true", help="with --compare: do not restrict to the overlapping time window")
    args = ap.parse_args()
    if args.no_color:
        USE_COLOR = False

    if args.compare:
        if len(args.compare) > 2:
            ap.error("--compare takes BOARD.csv and optionally LAPTOP.csv")
        laptop_csv = args.compare[1] if len(args.compare) == 2 else str(Path(args.log_dir) / f"{utc_now():%Y-%m-%d}.csv")
        for p in (args.compare[0], laptop_csv):
            if not os.path.exists(p):
                sys.exit(f"no such log: {p}")
        return compare(args.compare[0], laptop_csv, args.all_time)

    try:
        return asyncio.run(run(args))
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
