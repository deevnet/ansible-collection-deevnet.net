#!/usr/bin/env python3
"""Write the core router's saved configuration to a USB stick for a new box.

A new or spare core router is built by installing OPNsense from USB and letting
the installer's configuration importer read config.xml from a second stick. The
box then boots as the router it replaces: every interface, VLAN, DHCP and DNS
setting, firewall rule, certificate and the automation's API key.

The configuration names the old box's network ports (re0, re1, ...). A box whose
ports have other names (an Intel box has igc0, igc1, ...) boots into the
console's interface assignment prompt instead. So this script renames them on
the way, from --map OLD=NEW pairs, and the box comes up on the right ports.

What it does:

  1. Reads the vaulted backup, backups/<site>/<host>/config.xml.vault, as
     committed on the inventory's origin/main (fetched first), and decrypts it
     in memory. It asks for the vault password once.
  2. Renames the ports. Only whole device names are renamed, wherever a text
     node names a device or a comma-separated list of them: re0, and its VLAN
     devices re0_vlan10 and the like. Certificates and keys are never touched.
     It refuses if a mapped name is left over or nothing was renamed, and
     prints the interface assignments it ends with.
  3. Checks the device is a USB disk with nothing mounted, shows it, and asks
     for its name to be typed back. Then it wipes it, makes one FAT32 partition
     labelled OPNCONF, and writes conf/config.xml there. It remounts the stick
     and checks the file reads back identical.

The plaintext goes from memory straight to the stick, never to a file on this
machine. The stick holds the router's private keys from then on: wipe it with
--wipe as soon as the router has imported it.

Device work runs through sudo.

Usage:
  router-spare-config.py --inventory DIR --site SITE --host HOST \\
                         --device /dev/sdX --map re0=igc0 --map re1=igc1
  router-spare-config.py --device /dev/sdX --wipe
"""

import argparse
import getpass
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

# A device name: a driver name and unit number, optionally a VLAN suffix.
DEVICE_RE = re.compile(r"^(?P<base>[a-z]+[0-9]+)(?P<suffix>_vlan[0-9]+)?$")
# A text node that is one device name or a comma-separated list of them.
TEXT_NODE_RE = re.compile(r">([^<>]*)<")
LABEL = "OPNCONF"
MAX_SIZE = 256 * 1024**3  # anything bigger is not a USB stick


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


# ---------- the configuration ----------

def read_backup(inventory: Path, site: str, host: str) -> tuple[bytes, str]:
    rel = f"backups/{site}/{host}/config.xml.vault"
    run(["git", "-C", str(inventory), "fetch", "-q", "origin"])
    blob = subprocess.run(["git", "-C", str(inventory), "show", f"origin/main:{rel}"],
                          capture_output=True)
    if blob.returncode != 0:
        sys.exit(f"No {rel} on the inventory's origin/main.")
    when = subprocess.run(["git", "-C", str(inventory), "log", "-1", "--format=%cI %h",
                           "origin/main", "--", rel], capture_output=True, text=True).stdout.strip()
    return blob.stdout, when


def decrypt(blob: bytes) -> bytes:
    from ansible.parsing.vault import VaultLib, VaultSecret
    password = getpass.getpass("Inventory vault password: ").encode()
    vault = VaultLib([("default", VaultSecret(password))])
    try:
        plaintext = vault.decrypt(blob)
    except Exception:
        sys.exit("That password does not open the backup. Nothing was written.")
    if b"<opnsense>" not in plaintext:
        sys.exit("The backup decrypts, but it is not an OPNsense configuration.")
    return plaintext


def rename_ports(xml: str, mapping: dict[str, str]) -> tuple[str, dict[str, int]]:
    counts = {old: 0 for old in mapping}

    def one(token: str) -> str:
        m = DEVICE_RE.match(token)
        if m and m["base"] in mapping:
            counts[m["base"]] += 1
            return mapping[m["base"]] + (m["suffix"] or "")
        return token

    def node(m: re.Match) -> str:
        text = m.group(1)
        tokens = text.split(",")
        if not all(DEVICE_RE.match(t) for t in tokens):
            return m.group(0)
        return ">" + ",".join(one(t) for t in tokens) + "<"

    return TEXT_NODE_RE.sub(node, xml), counts


def leftovers(xml: str, mapping: dict[str, str]) -> list[str]:
    left = set()
    for text in TEXT_NODE_RE.findall(xml):
        for t in text.split(","):
            m = DEVICE_RE.match(t)
            if m and m["base"] in mapping:
                left.add(t)
    return sorted(left)


def assignments(xml: str) -> list[tuple[str, str, str]]:
    root = ET.fromstring(xml)
    out = []
    section = root.find("interfaces")
    for iface in (section if section is not None else []):
        out.append((iface.tag, iface.findtext("if", ""), iface.findtext("descr", "")))
    return out


# ---------- the stick ----------

def check_device(dev: str) -> dict:
    info = json.loads(subprocess.run(
        ["lsblk", "-J", "-b", "-o", "NAME,PATH,TYPE,TRAN,SIZE,MODEL,MOUNTPOINTS", dev],
        check=True, capture_output=True, text=True).stdout)["blockdevices"][0]
    if info["type"] != "disk":
        sys.exit(f"{dev} is a {info['type']}, not a whole disk. Give the disk, e.g. /dev/sda.")
    if info.get("tran") != "usb":
        sys.exit(f"{dev} is not a USB disk (transport: {info.get('tran')}). Refusing.")
    if int(info["size"]) > MAX_SIZE:
        sys.exit(f"{dev} is larger than 256 GB: not a USB stick. Refusing.")
    mounted = [p for c in [info] + info.get("children", []) for p in c.get("mountpoints") or [] if p]
    if mounted:
        sys.exit(f"{dev} has mounted filesystems ({', '.join(mounted)}). Unmount them first.")
    return info


def confirm(info: dict, action: str) -> None:
    size = int(info["size"]) / 1024**3
    print(f"\n{info['path']}: {(info.get('model') or '').strip()}, {size:.1f} GiB, USB")
    run(["lsblk", "-o", "NAME,SIZE,FSTYPE,LABEL", info["path"]])
    print(f"\nEverything on it is erased, then {action}.")
    if input(f"Type {info['path']} to go on: ").strip() != info["path"]:
        sys.exit("Not confirmed. Nothing was written.")


def write_stick(dev: str, data: bytes) -> None:
    part = dev + ("p1" if dev[-1].isdigit() else "1")
    run(["sudo", "wipefs", "-q", "-a", dev])
    run(["sudo", "sfdisk", "-q", dev], input=b"label: dos\ntype=c\n")
    run(["sudo", "partprobe", dev])
    run(["sudo", "udevadm", "settle"])
    run(["sudo", "mkfs.vfat", "-F", "32", "-n", LABEL, part], stdout=subprocess.DEVNULL)
    want = hashlib.sha256(data).hexdigest()
    with tempfile.TemporaryDirectory(prefix="opnconf-") as mnt:
        run(["sudo", "mount", part, mnt])
        try:
            run(["sudo", "mkdir", "-p", f"{mnt}/conf"])
            run(["sudo", "tee", f"{mnt}/conf/config.xml"], input=data, stdout=subprocess.DEVNULL)
            run(["sync"])
        finally:
            run(["sudo", "umount", mnt])
        run(["sudo", "mount", "-o", "ro", part, mnt])
        try:
            got = subprocess.run(["sudo", "cat", f"{mnt}/conf/config.xml"],
                                 check=True, capture_output=True).stdout
        finally:
            run(["sudo", "umount", mnt])
    if hashlib.sha256(got).hexdigest() != want:
        sys.exit(f"conf/config.xml on {part} does not read back identical. Wipe the stick (--wipe) and retry.")


def wipe_stick(dev: str) -> None:
    run(["sudo", "wipefs", "-q", "-a", dev])
    # Flash remaps blocks, so overwriting one file proves nothing: zero the whole device.
    run(["sudo", "dd", "if=/dev/zero", f"of={dev}", "bs=4M", "oflag=direct", "status=progress"],
        check=False)
    run(["sync"])


# ---------- main ----------

def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--device", required=True, help="the USB stick, a whole disk such as /dev/sda")
    ap.add_argument("--wipe", action="store_true", help="zero the stick after the router imported it")
    ap.add_argument("--inventory", type=Path)
    ap.add_argument("--site")
    ap.add_argument("--host")
    ap.add_argument("--map", action="append", default=[], metavar="OLD=NEW",
                    help="rename a port, e.g. re0=igc0; repeat for each")
    args = ap.parse_args()

    info = check_device(args.device)

    if args.wipe:
        confirm(info, "it is zeroed end to end (several minutes)")
        wipe_stick(args.device)
        print(f"\n{args.device} zeroed.")
        return

    if not (args.inventory and args.site and args.host):
        ap.error("--inventory, --site and --host are needed to write a configuration")
    mapping = {}
    for pair in args.map:
        old, sep, new = pair.partition("=")
        if not (sep and DEVICE_RE.match(old) and DEVICE_RE.match(new)):
            ap.error(f"--map {pair}: give OLD=NEW device names, e.g. re0=igc0")
        mapping[old] = new

    blob, when = read_backup(args.inventory, args.site, args.host)
    print(f"Backup: origin/main, last changed {when}")
    xml = decrypt(blob).decode()

    if mapping:
        xml, counts = rename_ports(xml, mapping)
        for old, n in counts.items():
            print(f"  {old} -> {mapping[old]}: {n} renamed")
        if any(n == 0 for n in counts.values()):
            sys.exit("A mapped port appears nowhere in the configuration. Check --map. Nothing was written.")
        if left := leftovers(xml, mapping):
            sys.exit(f"Still named after the old box: {', '.join(left)}. Nothing was written.")
    try:
        assigned = assignments(xml)
    except ET.ParseError as e:
        sys.exit(f"The configuration no longer parses ({e}). Nothing was written.")
    print("\nInterface assignments the box will boot with:")
    for name, dev, descr in assigned:
        print(f"  {name:<8} {dev:<16} {descr}")

    confirm(info, f"conf/config.xml for {args.host} is written to it")
    write_stick(args.device, xml.encode())
    print(f"\nWritten and read back: {args.device}, partition {LABEL}, conf/config.xml.")
    print("It holds the router's private keys. Once the router has imported it, run:")
    print(f"  make router-spare-wipe DEV={args.device}")


if __name__ == "__main__":
    main()
