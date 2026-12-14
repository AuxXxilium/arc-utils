<center><img width="845" alt="arc_loader" src="https://github.com/AuxXxilium/arc/raw/page/docs/arc_loader.png?raw=true"></center>

# These are Utilities for usage with Arc Loader / Xpenology

## Root login to DSM

```
sudo -i
```

---

## AppInstaller

- Thanks to [@ohyeah521](https://github.com/ohyeah521) for the help

Install & patch or activate the following apps on your Arc or Xpenology NAS:
- Active Backup for Business (3.2.1-25059)
- Active Backup for Business G Suite (2.2.6-14205)
- Active Backup for Business Office 365 (2.6.1-14214)
- Advanced Media Extensions (4.0.0-4025)
- MailPlus Server (3.3.0-21523, 3.4.0-21566, 3.4.1-21569, 4.0.1-31663)
- Surveillance Station (9.2.4-11880, 9.2.5-11979, 9.3.0-12143)
- Surveillance Video Extension (1.1.0-0101)
- AI Console (1.2.0-0480, 1.2.1-0483)

Patch the following apps on your Arc or Xpenology NAS (if installed):
- MailPlus Server (3.3.0-21523)
- MailPlus Server (3.4.0-21566)
- MailPlus Server (3.4.1-21569)
- MailPlus Server (4.0.1-31663)
- Surveillance Station (9.2.4-11880) Default, and the DVA1622 (OpenVINO) build on a DVA1622
- Surveillance Station (9.2.5-11979) Default, and the DVA3221 build on a DVA3221
- Surveillance Station (9.3.0-12143) only Default

The DVA builds are offered only on DVA1622 / DVA3221; other models get the Default build.
Surveillance Station 9.3.1-12277 (the current Package Center build) cannot be patched:
its binaries are recompiled. When it is installed, the AppInstaller offers to replace it
with 9.3.0-12143 (recordings and settings are kept). If an install is refused, it shows
the reason Package Center gave.

Surveillance Station and MailPlus Server are patched in place from embedded
byte-patch manifests (no downloads); the original files are backed up first and
can be restored from the app's submenu.

How-to use:
1. Download the appinstaller script to your Arc or Xpenology NAS.
2. Execute the script to install or activate the app.
3. Follow the prompts to complete the process.

This needs to run as 'root' (Usage at own risk):

```
curl -fsSL https://appinstaller.xpenology.tech -o /root/appinstaller && chmod +x /root/appinstaller
```
```
/root/appinstaller
```

---

## Arc Benchmark

How-to use:
1. Download the benchmark script to your Xpenology NAS.
2. Execute the script to run the benchmark.
3. Follow the prompts to complete the benchmark process.

Benchmark:
- Storage read speed test using hdparm for quick disk performance estimation
- Storage I/O performance test using fio across multiple read/write scenarios
- Hardware transcoding performance test using [VCRT](./apps) (if iGPU/GPU is available)
- CPU performance test using local cpu benchmark solution

This needs to run as 'root' (Usage at own risk):

```
curl -fsSL https://bench.xpenology.tech -o /root/bench.sh && chmod +x /root/bench.sh
```
```
/root/bench.sh
```

Results you choose to submit are posted to the Discord benchmark channel and
the CPU/GPU scores are collected at
[arc.xpenology.tech/scores](https://arc.xpenology.tech/scores),
a public list (no login) with search. Selecting an entry shows the DSM model
and version reported with each run. No username or hostname is stored.

---

## VCRT (Video Compute Runtime)

Complete audio/video transcoding and compute solution with hardware acceleration support for Synology DSM.

Features:
- NVIDIA NVENC/NVDEC hardware acceleration
- Intel Quick Sync Video (QSV)
- VAAPI support
- Vulkan and OpenCL acceleration
- High-performance video encoding/decoding for transcoding and streaming

For build instructions and installation details, see the [Apps](./apps).

---

## Arc PVE Toolkit

- Thanks to [@And-rix](https://github.com/And-rix) for this solution

How-to use:
1. Download the toolkit script to your Proxmox VE (PVE) server.
2. Execute the script to install or update Arc Loader on your PVE server.
3. Follow the prompts to complete the installation or update process.

This needs to run in PVE Shell (Usage at own risk):

Toolkit:
```
curl -fsSL https://pvetoolkit.xpenology.tech -o /root/arc-toolkit.sh && chmod +x /root/arc-toolkit.sh
```
```
/root/arc-toolkit.sh
```

---

## Checksums

`SHA256SUMS` lists `arc-bench.sh` and `appinstaller`. A workflow rewrites the file after every push to main that changes them.

Arc Control 5.0.42 and later does not take either file from main. Each version pins one arc-utils commit and ships that commit's `SHA256SUMS`: it runs the benchmark it was built with and downloads the AppInstaller of that commit, and runs neither unless it matches. A push here changes nothing on a NAS until an Arc Control release moves the pin. arc-bench.sh in turn fetches its test video from a fixed commit and checks it against `BENCH_VIDEO_SHA256`.

To check a copy yourself:

```
curl -fsSLO https://github.com/AuxXxilium/arc-utils/raw/refs/heads/main/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```
