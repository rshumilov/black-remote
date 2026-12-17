"""Validate build parameters before placing them in a signed bundle."""
import ipaddress
import sys

networks = tuple(map(ipaddress.IPv4Network, (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10",
)))
if len(sys.argv) != 3:
    sys.exit("Expected Black and White IPv4 addresses")
try:
    addresses = [ipaddress.IPv4Address(value) for value in sys.argv[1:]]
except ValueError:
    sys.exit("Set BR_BLACK and BR_WHITE to the private IPv4 addresses of the two Macs.")
if addresses[0] == addresses[1]:
    sys.exit("Each Mac needs its own address.")
for ip, raw in zip(addresses, sys.argv[1:]):
    if str(ip) != raw or not any(ip in network for network in networks):
        sys.exit("Use two private LAN or Tailscale IPv4 addresses.")
