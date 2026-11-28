#!/usr/bin/env python3
"""Ansible dynamic inventory from the OpenTofu topology_contract output (DEC-04).

    ansible-inventory -i config/inventory/tofu_inventory.py --graph
    config/inventory/tofu_inventory.py --list | --host <name>

Reads `tofu output -json topology_contract` through tofu/run.sh (which decrypts the state
with the Keychain passphrase). Set TOPOLOGY_CONTRACT_FILE to read a JSON file instead
(tests, CI). Refuses any schema_version it does not know, so a contract change can't be
half-understood.

Groups: site_<site>, role_<role>, tenant_<tenant>, dataclass_<class>.
Host vars: ansible_host, ansible_user (ops), cloud_ref (the contract entry), and for hosts
with a jump an ssh ProxyJump through that host's address. No static hosts.ini (INV-03).
"""
import ipaddress
import json
import os
import re
import subprocess
import sys

SUPPORTED_SCHEMA = 1
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ANSIBLE_USER = "ops"
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
GROUP_PART_RE = re.compile(r"^[a-z0-9_]+$")
REQUIRED = ("site", "role", "tenant", "data_class", "address", "jump", "vm_id")
# Plane 2 (wg0). The workstation's single macOS tunnel carries both planes and macOS picks
# 10.90.253.10 as source on it; edge gateways accept only 10.90.254.10 from the operator,
# so SSH to wg0 addresses binds that source explicitly.
WG0_NET = ipaddress.ip_network("10.90.254.0/24")
OPERATOR_WG0_IP = "10.90.254.10"


def on_wg0(address):
    try:
        return ipaddress.ip_address(address) in WG0_NET
    except ValueError:
        return False


def fail(msg):
    sys.stderr.write("tofu_inventory: %s\n" % msg)
    sys.exit(1)


def load_contract():
    path = os.environ.get("TOPOLOGY_CONTRACT_FILE")
    if path:
        with open(path) as f:
            return json.load(f)
    run = os.path.join(REPO, "tofu", "run.sh")
    r = subprocess.run([run, "output", "-json", "topology_contract"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail("tofu output failed: %s" % (r.stderr.strip().splitlines() or ["(no stderr)"])[-1])
    return json.loads(r.stdout)


def build(contract):
    if contract.get("schema_version") != SUPPORTED_SCHEMA:
        fail("topology_contract schema_version %r is not supported (expected %d)"
             % (contract.get("schema_version"), SUPPORTED_SCHEMA))
    hosts = contract.get("hosts")
    if not isinstance(hosts, dict) or not hosts:
        fail("topology_contract has no hosts")

    groups = {}
    hostvars = {}

    def add(group, host):
        groups.setdefault(group, {"hosts": []})["hosts"].append(host)

    for name, h in sorted(hosts.items()):
        if not NAME_RE.match(name):
            fail("host name %r is not a valid hostname" % name)
        missing = [k for k in REQUIRED if k not in h]
        if missing:
            fail("host %s lacks %s" % (name, ", ".join(missing)))
        for key, prefix in (("site", "site"), ("role", "role"), ("tenant", "tenant"), ("data_class", "dataclass")):
            value = h[key]
            if value is None:
                continue
            if not GROUP_PART_RE.match(str(value)):
                fail("host %s: %s %r can't be a group name" % (name, key, value))
            add("%s_%s" % (prefix, value), name)
        hv = {
            "ansible_host": h["address"],
            "ansible_user": ANSIBLE_USER,
            "cloud_ref": h,
        }
        if h["jump"] is not None:
            jump = hosts.get(h["jump"])
            if jump is None:
                fail("host %s jumps through %r, which is not in the contract" % (name, h["jump"]))
            if jump.get("jump") is not None:
                fail("host %s: jump host %s itself needs a jump; chains are not supported" % (name, h["jump"]))
            if on_wg0(jump["address"]):
                # ProxyJump can't carry BindAddress, so jump with an explicit ProxyCommand.
                hv["ansible_ssh_common_args"] = (
                    "-o ProxyCommand=\"ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "
                    "-b %s -W %%h:%%p %s@%s\"" % (OPERATOR_WG0_IP, ANSIBLE_USER, jump["address"]))
            else:
                hv["ansible_ssh_common_args"] = "-o ProxyJump=%s@%s" % (ANSIBLE_USER, jump["address"])
        elif on_wg0(h["address"]):
            hv["ansible_ssh_common_args"] = "-o BindAddress=%s" % OPERATOR_WG0_IP
        hostvars[name] = hv

    groups["all"] = {"children": sorted(groups)}
    groups["_meta"] = {"hostvars": hostvars}
    return groups


def main(argv):
    if len(argv) == 2 and argv[1] == "--list":
        print(json.dumps(build(load_contract()), indent=2, sort_keys=True))
    elif len(argv) == 3 and argv[1] == "--host":
        inv = build(load_contract())
        print(json.dumps(inv["_meta"]["hostvars"].get(argv[2], {}), indent=2, sort_keys=True))
    else:
        sys.stderr.write("usage: %s --list | --host <name>\n" % argv[0])
        sys.exit(2)


if __name__ == "__main__":
    main(sys.argv)
