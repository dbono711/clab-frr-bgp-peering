# Host sFlow (`hsflowd`) — manual install reference

Reference for installing `hsflowd` yourself on the stock
`quay.io/frrouting/frr:10.6.1` image (the one every FRR node in this lab
uses), as an alternative to the pre-built `sflow/clab-frr` image (which
bundles FRR + `hsflowd` on Alpine and configures the agent through env vars:
`COLLECTOR`, `POLLING`, `SAMPLING`, ...).

## Base image

`quay.io/frrouting/frr:10.6.1` is **Alpine**, not Debian:

```
tsp-a-r1:/# cat /etc/*-release
3.22.4
NAME="Alpine Linux"
ID=alpine
VERSION_ID=3.22.4
```

This matters because the install steps below use `apk`, not `apt-get`. There
is no `hsflowd`/`host-sflow` package in Alpine's `main`/`community`/`testing`
repos (checked against `pkgs.alpinelinux.org`) — it has to be built from
source, which is exactly what `sflow/clab-frr`'s own Dockerfile does on the
same Alpine base.

FRR config itself needs **no changes** for basic sFlow export — `hsflowd`
samples packets and reads interface counters directly from the kernel
(`pcap`/netlink), independent of `bgpd`/`zebra`. The `bmp targets GOBMP`
block already present on each router (see `bmp/README.md`) is a separate,
unrelated telemetry path.

## Steps

1. **Deploy the lab, then exec into the target node:**
   ```
   docker exec -it clab-frr-bgp-tsp-a-r1 bash
   ```

2. **Install build dependencies with `apk`:**
   ```
   apk add --no-cache git build-base libpcap-dev linux-headers clang
   ```
   - `build-base` is Alpine's equivalent of Debian's `build-essential`.
   - `linux-headers` is required specifically on Alpine — musl's `libc-dev`
     doesn't ship the kernel netlink headers (`linux/rtnetlink.h`, etc.)
     that the `HOST` feature's interface/counter-reading code needs.
   - `clang` is required separately from `build-base` (which only provides
     `gcc`) — `src/Linux/Makefile` hardcodes `CC=clang` for the main
     `hsflowd` daemon build specifically (the `src/sflow`/`src/json`
     sub-libraries build with `gcc` and don't need it). Alpine 3.22's
     package is versioned (`clang20`) but `Provides: clang`, so `apk add
     clang` resolves correctly.

3. **Clone, and patch a known `master` bug before building:**
   ```
   git clone https://github.com/sflow/host-sflow.git
   cd host-sflow
   apk add --no-cache sed
   sed -i '/int crashFD;/d' src/Linux/hsflowd.h
   sed -i '/typedef struct _HSP {/a\    int crashFD;' src/Linux/hsflowd.h
   make FEATURES="PCAP"
   make install
   ```
   The patch works around a real portability bug in current `master`:
   `hsflowd.h:56` only defines `HAVE_BACKTRACE` when
   `defined(__GLIBC__) || defined(__UCLIBC__)` — neither is true on musl, so
   it's undefined on Alpine — and the `crashFD` struct field is declared
   only inside `#ifdef HAVE_BACKTRACE` (`hsflowd.h:601-606`). But the
   crash-handling code added by two 2026-06-11 commits (the `-C` flag
   feature) references `sp->crashFD` in `hsflowd.c` **unconditionally**,
   outside any `HAVE_BACKTRACE` guard, so it fails to compile wherever
   `HAVE_BACKTRACE` is unset — Alpine/musl included. The `sed` commands move
   the `crashFD` declaration outside the `#ifdef` so it's always present
   (only `backtracePtrs`, which is genuinely unused without backtrace
   support, needs to stay gated). If upstream fixes this, the `sed` calls
   become no-ops-turned-errors (nothing to delete) — check first if a fresh
   `git pull` still hits `no member named 'crashFD'` before re-applying.

   Base interface/counter reading isn't gated behind `FEATURES` at all — it's
   always compiled. `FEATURES` only controls which optional plugin modules
   (`mod_*.so`) get built. **Don't use `FEATURES="HOST"`** — despite the
   name, it's not a minimal "just monitor this host" flag, it's a meta-bundle
   (`src/Linux/Makefile`: `FEATURES_HOST = NFLOG PCAP TCP DOCKER KVM OVS DBUS
   SYSTEMD PSAMPLE DENT DROPMON NLROUTE`) that silently pulls in eleven
   unrelated modules, each with its own dev-library requirement (`libnfnetlink-dev`
   for NFLOG, `dbus-dev` for DBUS/SYSTEMD, `libvirt-dev` for KVM, ...). The
   `hsflowd.conf` below only uses `pcap { dev = ... }`, so `PCAP` alone is
   all this build needs — it requires nothing beyond the `libpcap-dev`
   already installed in step 2 (`-lpcap`, no extra headers per the
   Makefile). Add `TCP` to `FEATURES` (plus a `tcp { }` stanza in the conf)
   later if you also want per-connection TCP RTT/retransmit stats — it needs
   nothing beyond `linux-headers`, already installed.

4. **Configure `/etc/hsflowd.conf`.** Full directive reference:
   ```
   sflow {
     # Agent IP Selection
     agent.cidr = 10.0.0.0/8          # Prefer IPs in this CIDR range
     agent.cidr = !192.168.0.0/16     # Exclude IPs in this range
     agent = eth0                      # Use IP from specific interface

     # Collector Configuration
     collector { ip = 10.100.12.13 }
     collector { ip = 10.122.1.2 UDPPort = 6343 }

     # DNS-SD Discovery
     dns-sd { domain = .mycompany.com }

     # Sampling & Polling
     polling = 30                      # Counter-polling interval (seconds)
     sampling = 400                    # Default 1-in-N sampling rate
     sampling.10G = 10000              # Speed-specific sampling rates
     sampling.bps_ratio = 2000000      # Divisor for speed-based calculation
     sampling.http = 50                # HTTP/web server sampling
     sampling.app.myapp = 20           # Application-specific sampling

     # Packet Sampling Modules
     pcap { dev = eth0 sampling = 1000 promisc = on }
     nflog { group = 5 probability = 0.0025 }
     ulog { group = 2 probability = 0.01 }
     psample { group = 1 egress = on }

     # Monitoring Modules
     tcp { }
     dropmon { limit = 50 }
     kvm { }
     docker { markTraffic = on }
     containerd { markTraffic = on }
     ovs { }
     xen { }
     nvml { }
     systemd { markTraffic = on }
     dbus { }
     json { udpport = 36343 }
     dent { sw = on switchport = enp.* }
     vpp { osIndex = on }
   }
   ```

   In practice, only a small subset is needed — `pcap` per data interface,
   defaults aligned with `sflow/clab-frr`'s 1-in-1000 / 30s defaults:
   ```
   sflow {
     agent = eth0
     polling = 30
     sampling = 1000
     sampling.bps_ratio = 0
     collector { ip = <collector-ip> udpport = 6343 }

     pcap { dev = eth1 }
     pcap { dev = eth2 }
   }
   ```

5. **Start the daemon.** Containers here don't run an init system (no
   systemd, no OpenRC service manager active), so `service hsflowd start`
   won't do anything — run the binary directly:
   ```
   hsflowd            # daemonizes
   # or, for troubleshooting:
   hsflowd -dd        # foreground, verbose
   ```
   Check `/var/log/syslog` (or stdout in `-dd` mode), confirm with
   `ps aux | grep hsflowd`.

6. **Persistence.** All of the above only applies to the running container
   instance — a `containerlab destroy`/redeploy loses it. Making it
   permanent means adding these steps to the node's `*.sh` exec script
   (already run on container start per `lab.yml`) or baking a custom image.
   `tsp-a-r1` in this lab uses the baked-image path — see the next section.

## Building a custom image

`hsflowd.Dockerfile` (in this repo) bakes steps 2-4 above into a
multi-stage build on top of `quay.io/frrouting/frr:10.6.1` — the build
toolchain (`gcc`/`clang`/`git`/dev headers) stays in the builder stage only;
the final image just has the compiled `hsflowd` binary, its plugin modules,
and the runtime `libpcap.so`. This avoids repeating the manual build inside
every container every time a lab is redeployed.

Build it once:
```
docker build -f hsflowd.Dockerfile -t frr-hsflowd:10.6.1 .
```
This registers `frr-hsflowd:10.6.1` in the local Docker image store — it
isn't tied to this repo's checkout, so it's reusable from any `lab.yml` on
the same Docker host, the same way you'd reference any other image.

`tsp-a-r1` in this lab's `lab.yml` already uses it, with `/etc/hsflowd.conf`
bound the same way `frr.conf`/`daemons`/`vtysh.conf` are:
```yaml
tsp-a-r1:
  kind: linux
  image: frr-hsflowd:10.6.1
  mgmt-ipv4: 172.16.1.4
  binds:
    - logs:/etc/frr/logs
    - tsp-a-r1/daemons:/etc/frr/daemons
    - tsp-a-r1/frr.conf:/etc/frr/frr.conf
    - tsp-a-r1/vtysh.conf:/etc/frr/vtysh.conf
    - tsp-a-r1/hsflowd.conf:/etc/hsflowd.conf
    - tsp-a-r1/tsp-a-r1.sh:/config/tsp-a-r1.sh
  exec:
    - bash /config/tsp-a-r1.sh
```
`image:` only needs to be overridden per-node like this — every other node
stays on the kind-level `quay.io/frrouting/frr:10.6.1`. This Dockerfile only
builds the binary in; it doesn't start it. `tsp-a-r1.sh` does that (see
step 5 above) — `tsp-a-r2` and `tsp-a-r3` have `hsflowd.conf` files checked
in too, but aren't switched to this image or started yet.

## FRR BGP peering (RTBH / FlowSpec injection)

`tsp-a-r1` and `tsp-a-r2` each peer with the collector over iBGP
(`neighbor 172.16.1.23`, port `1179`, `remote-as 64514`) under two
address-families — `ipv4 unicast` (for RTBH route injection) and
`ipv4 flowspec`. The collector is marked `route-reflector-client` under
`ipv4 flowspec` specifically so a FlowSpec rule injected at one RR gets
reflected to the other RR (`BORDER-PEER`) and to `tsp-a-r3` (`PE-CLIENT`) —
standard RR rules don't relay a route learned from one non-client peer to
another non-client peer, so without it FlowSpec injected at `tsp-a-r1` would
never reach `tsp-a-r2`. Both address-families deny anything being advertised
back to the collector (`route-map DENY_ALL out`) — it only ever injects,
it never needs routes sent to it. `tsp-a-r3` has no direct session to the
collector; it only receives injected routes via reflection through its
existing iBGP sessions to `tsp-a-r1`/`tsp-a-r2`.

Full detail — the `RTPROP` settings driving the collector's `controller`
node, the redundant dual-RR design, and how this ties into the existing
RTBH blackhole-community policy — is in the main
[README.md](README.md#ddos-mitigation-sflow--ddos-protect).

## Verification

- `docker exec -it clab-frr-bgp-tsp-a-r1 ps aux | grep hsflowd` — confirms
  the agent is running.
- `http://172.16.1.23:8008/agents/json` (the `controller` node's sFlow-RT
  REST API) or its web UI at `http://localhost:8008` — `tsp-a-r1` should
  appear as a reporting agent within one polling interval (30s).
