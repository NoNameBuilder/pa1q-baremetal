# pa1q Wi-Fi: what the shipped firmware proves, and what is missing

Host-side groundwork only: no phone was touched, no partition was read
beyond files already on disk, and nothing here brings the radio up. The
claim in `docs/pa1q.md:177` (M5, "Wi-Fi (WCN7850)") was unverified until
this pass. It now checks out, with the codename and bus pinned below.

## Verdict

| Question | Answer |
|---|---|
| Chip | **Qualcomm WCN7850** ("kiwi" in Qualcomm's and Samsung's naming) |
| Bus | **PCIe**, device `0x1107` on the SoC's single PCIe root complex (`pcie0`) |
| Transport/control | **MHI** channels over PCIe; firmware service spoken to over **QRTR/QMI** (WLFW) |
| Firmware | Linux-style ELF32 segment images loaded by paddr: `amss20.bin` (WLAN firmware), `phy_ucode20.elf`, `bdwlan.elf` (board data), plus non-ELF `regdb.bin` |
| Stock Android driver | vendor modules `cnss2.ko` + `qca_cld3_kiwi_v2.ko` — **not** ath12k (see below) |
| XNU 12377.141.1 hakios | no WCN7850 anything; the gap is the whole stack (see below) |

## Evidence

**Board overlay (CDZIF, authoritative for pa1q).** The shipped
`dtbo.img.lz4` holds 56 entries; entry 37 is the PA1Q overlay, board-id 3
(`artifacts/firmware/s931b-cdzif/NOTES.md:75-77,149-154` gives the
reproduction commands). Decompressed to DTS, it contains:

- `wlan_kiwi: qcom,cnss-kiwi@b0000000` with `compatible =
  "qcom,cnss-kiwi"` and `supported-ids = <0x1107>` — the PCI device id,
  in the CNSS platform node, next to the wlan-en (tlmm gpio `0x10`),
  bt-en and sw-ctrl pins and nine `vdd-wlan-*` regulator supplies.
- `cnss_wlan_region` in reserved-memory: `shared-dma-pool`, reusable,
  aligned `0x400000`, size `0x2000000` (32 MiB of MSA-style memory).
- `cnss_pci0` under `pcie0_rp`: the PCIe endpoint's IOMMU group and its
  two memory regions (`cnss_wlan_mem` plus an IOMMU partition covering
  `0x98000000` + `0xb0000000 0x50000000`).

**SoC base DT (vendor_boot reference table, `dtb09.dts`, `qcom,sun`).**
Only `pcie@1c00000` exists (`pcie0: pcie@1c00000` at `dtb09.dts:21360`,
`compatible = "qcom,pci-msm"` at `:21361`, `perst-gpio`/`wake-gpio` at
`:21373-21374`). There is no `wpss` remoteproc and no `wlan_msa_region`
on Sun — those belong to the Kera/Tuna reference boards in the same
table and must not be conflated with pa1q. The CNSS hints that do exist:
`qcom,qrtr-mhi-cnss` (`dtb09.dts:12905`, `compatible = "qcom,qrtr-mhi"`),
and `sdhc_2` at `:9287` is disabled with `no-sdio;` at `:9295` — no SDIO
Wi-Fi on this SoC.

**Chip id cross-check (GKI tree).** `drivers/net/wireless/ath/ath12k` in
`pa1q-kernel/android15-6.6` names the same id:
`#define WCN7850_DEVICE_ID 0x1107` (`pci.c:40`), in the PCI table at
`pci.c:44`, matched at `pci.c:1256` and mapped to
`ATH12K_HW_WCN7850_HW20` at `pci.c:1264`; the hw entry is
`"wcn7850 hw2.0"` with firmware dir `"WCN7850/hw2.0"` (`hw.c:908-912`).
So `supported-ids = <0x1107>` in the Samsung overlay and ath12k's
WCN7850 are the same part. Note ath12k also expects files named
`amss.bin`/`m3.bin` (`hw.h:81-82`) — stock ships `amss20.bin` /
`phy_ucode20.elf`, so the name mapping is part of the port, not a copy.

**Firmware blobs (CZF1 vendor image, closest on disk).**
`~/root-my-galaxy-s931b/scratch_czf1/vendor_a/firmware/kiwi/`:

| File | Size | Shape |
|---|---|---|
| `amss20.bin` | 6,426,688 | ELF32 LE ARM EXEC, entry `0x17a4300`, **26 program headers, no sections**; first two PHDRs are NULL-type metadata, then LOADs at their paddr |
| `bdwlan.elf` | 88,760 | ELF32, 1 LOAD (off `0x400`, vaddr/paddr `0x1000`, filesz `0x15400`), sections `.data`/`.noinit` (+ symtab) |
| `phy_ucode20.elf` | 299,660 | ELF32, 1 LOAD, sections `.per_phy` + `.shared` (e_machine reads 80386 — a placeholder; treat as data) |
| `regdb.bin` | 24,278 | **not ELF**: no magic, repeated country-code records (`FA`, `AX`, `AL`, …) from byte 0 |

`amss20.bin` names its own chip in-band: at file offset `0xa3cf8`,
`IMAGE_VARIANT_STRING=7850.wlanfw.eval_v2_TOQ`, and
`QC_IMAGE_VERSION_STRING=WLAN.HMT.2.0.c3-00424.1-…` at `0xa3d58`.
`fwparse.py` prints these three version strings and refuses `regdb.bin`
by name.

**Stock load path.** CDZIF's `stock.config` builds none of the in-tree
stack (`# CONFIG_CFG80211 is not set` at `:1638`,
`# CONFIG_WLAN_VENDOR_ATH is not set` at `:2631`): Android uses vendor
modules. In the CZF1 `modules.dep`, `qca_cld3_kiwi_v2.ko` depends on
`cnss2.ko`, `wlan_firmware_service.ko`, `mhi.ko` and `pci-msm-drv.ko`
(`modules.dep:71`), `cnss2.ko` depends on the same set (`:405`), and
`qrtr-mhi.ko` sits on `mhi` + `pci-msm-drv` (`:58`). Reading the stock
chain off the DT and the module deps: CNSS platform driver binds
`qcom,cnss-kiwi`, powers the rails/pins from the overlay node, the
PCIe link brings up device `0x1107`, and firmware/board-data/regdb are
taken from `firmware/kiwi/`. The exact DMA/QMI handshake words are
*not* established by anything here.

## XNU gap (xnu-12377.141.1 hakios tree)

Everything below is a grep/diff-level absence, verified over the tree
excluding `BUILD/`:

- `bsd/dev/board/board.h:367-368`: `radio_model` knows exactly three
  radios — 0 = WCN6750 on the SoC's own bus, 1 = WCN6855 on PCIe,
  2 = WCN3990 on SNOC. There is no value for a WCN7850/kiwi.
- `bsd/dev/board/wifi.c:6`: the working path is a WCN6750 whose
  firmware runs on the in-SoC WPSS Hexagon DSP — a part pa1q's Sun DT
  does not have.
- `bsd/dev/board/wifi3990.h:2,9-11`: the WCN3990/SNOC skeleton is
  explicitly "NOT RUN ON A PHONE, and nothing calls this yet".
- `iokit/Kernel/BoardWLAN.cpp:5-12`: `IO80211Controller`/`hakios_apple80211`
  is the registry-and-ioctl shim userspace binds to; it contains no
  radio driver behind it.
- Zero hits in the tree for `WCN7850`, `ath12k`, `cnss-kiwi`,
  `qrtr-mhi`. There is no PCIe Wi-Fi endpoint driver, no MHI host, no
  WLFW QMI client, and no loader for the `amss20.bin` segment table.

So the M5 Wi-Fi item needs, in order: PCIe RC bring-up of `pcie0`
(perst/wake as wired), an MHI host, a QRTR/QMI WLFW client for the
7850 service (ath12k uses service instance id 1,
`qmi.h:22` in the GKI tree), a paddr segment loader for `amss20.bin`
plus `phy_ucode20.elf`, a `bdwlan.elf` variant picker, a `regdb.bin`
reader, and only then MLME/CE work above it. ath12k in the GKI tree is
the reference for all of it, but it is Linux-shaped; nothing in XNU
links against anything like it today.

## What landed here

- `fwparse.py` — strict ELF32 inventory/extractor for the three ELF
  blobs: bounds-checks every program/section header, prints segments
  and sections, prints the image version strings, and with
  `--extract DIR` writes each non-empty LOAD's file bytes to
  `segNN-0x<paddr>.bin`. On the real CZF1 blobs it agrees with
  `readelf` segment for segment (26 PHDRs on `amss20.bin`, the single
  LOADs on the other two) and refuses `regdb.bin` as non-ELF.
  `NULL`-type PHDRs with filesz but no memsz are listed, never
  extracted as LOADs.
- `test-fwparse.py` + `test.sh` — synthetic fixtures in the two shipped
  shapes (no-sections multi-LOAD like `amss20.bin`, named-sections
  single-LOAD like `bdwlan.elf`), byte-exact extraction checks, and
  named refusals for every truncation class. Run: `wifi/test.sh`.

## Linux milestone 1 (2026-12-12): android15-6.6 tree audit — SUPERSEDED by M2 below

Read-only audit of `~/pa1q-kernel/android15-6.6`. No driver code.
Kept for provenance; the M2 section re-checks every row against
6.18.66 mainline and wins on conflict.

| Needed piece | In tree? | Evidence |
|---|---|---|
| ath12k driver | yes, complete | `drivers/net/wireless/ath/ath12k/Makefile:2-22` (core/hal/wmi/mac/qmi/dp/ce/hw/mhi/pci/...) |
| WCN7850 PCI match | yes | `pci.c:40` `WCN7850_DEVICE_ID 0x1107`, table `pci.c:44`, hw_rev pick `pci.c:1256-1264` |
| WCN7850 hw params | yes | `hw.c:907-964`: dir `WCN7850/hw2.0` (`:912`), board_size 256 KiB, `download_calib=false` (`:946`), WLFW ins id 1 (`:919`) |
| PCIe root driver for Sun | **no** | stock DT binds `qcom,pci-msm` (`dtb09.dts:21361`); `pcie-qcom.c` match table ends at `qcom,pcie-sm8550` (`:1636`) — no sm8750, and `qcom,pci-msm` appears nowhere under `drivers/`. Stock binder is vendor `pci-msm-drv.ko`, not in this tree. `PCIE_QCOM=y` alone binds nothing on pa1q |
| MHI host + fw load | yes | `drivers/bus/mhi/host/`; ath12k registers controller and hands MHI the amss path as `fw_image` with `fbc_download=true` (`ath12k/mhi.c:350,360-366,380`); MHI core boots from `fw_image` (`host/boot.c:425`) |
| QRTR over MHI | yes | `net/qrtr/mhi.c`; `config QRTR_MHI` at `net/qrtr/Kconfig:31` |
| QMI WLFW client | yes | `ath12k/qmi.c`: target-cap (`:2212`), mem-request response (`:2070`), board/regdb load (`:2825`), m3 info (`:2544`) |
| Remoteproc for wifi | not used | ath12k has no remoteproc path; the part self-boots over PCIe/MHI. Sun DT has no wpss node either |
| DT reserved memory | ath12k ignores it | zero `of_parse`/`of_property` hits in `ath12k/*.c`; host memory comes from QMI mem-requests (`qmi.c:2070`ff) via `dma_alloc_coherent`. Samsung's 32 MiB `cnss_wlan_region` (dtbo entry 37, `:13958`) is a CNSS-platform property; whether Samsung `amss20.bin` expects fixed MSA addresses is unproven |

### Config symbols for the BUILD owner

A Linux fragment needs (all citations in-tree):

- `CONFIG_ATH12K` — `ath/ath12k/Kconfig:2-9`. Depends on
  `MAC80211 && HAS_DMA && PCI` and `CRYPTO_MICHAEL_MIC`; selects
  `QCOM_QMI_HELPERS`, `MHI_BUS`, `QRTR`, `QRTR_MHI`.
- `CONFIG_CFG80211` (`net/wireless/Kconfig:20`) and `CONFIG_MAC80211`
  (`net/mac80211/Kconfig:2`, depends on CFG80211 at `:4`).
- `CONFIG_CRYPTO_MICHAEL_MIC` (`crypto/Kconfig:1023`).
- `CONFIG_MHI_BUS` (`drivers/bus/mhi/host/Kconfig:8`),
  `CONFIG_QRTR` (`net/qrtr/Kconfig:5`), `CONFIG_QRTR_MHI` (`:31`,
  depends on MHI_BUS), `CONFIG_QCOM_QMI_HELPERS`
  (`drivers/soc/qcom/Kconfig:113`, depends on NET) — the last four
  arrive via ATH12K selects; listed so the fragment can pin them.
- `CONFIG_PCIE_QCOM=y` (`drivers/pci/controller/dwc/Kconfig:268`) —
  necessary, **not sufficient**: no sm8750 match entry exists.
- Optional: `CONFIG_ATH12K_DEBUG` (`ath/ath12k/Kconfig:17`).

Current state: `arch/arm64/configs/gki_defconfig:316` has only
`PCIE_QCOM=y` of this set. Upstream `arm64/configs/defconfig` has
CFG80211/MAC80211/PCIE_QCOM/CRYPTO_MICHAEL_MIC but no ATH12K and no
QRTR_MHI. `pa1q-kernel-build/device/configs/pa1q_defconfig` is an XNU
config (36 `CONFIG_XNU_*` lines), no Linux symbols at all.

### Firmware naming map (ath12k request vs blobs on disk)

ath12k requests everything under `ath12k/WCN7850/hw2.0/`
(`core.h:846-847`, `hw.h:75-83`). Samsung ships `firmware/kiwi/`.

| ath12k wants | Role in tree | On Samsung disk | Verdict |
|---|---|---|---|
| `amss.bin` | MHI `fw_image`, loaded by host (`mhi.c:360-366`) | `amss20.bin` | Same role/shape (ELF32, 24 LOADs). Rename/repack needed; MHI FBC acceptance of Samsung's NULL-PHDR quirks unproven |
| `m3.bin` | **hard-required**: missing file fails boot (`qmi.c:2506-2513`, called at `:2854`) | nothing named `m3.bin` anywhere searched | **Gap.** `phy_ucode20.elf` equivalence unproven (see residuals) |
| `board-2.bin` | IE container, magic `QCA-ATH12K-BOARD` (`hw.h:77`, `core.c:252`), entry name from firmware-reported ids (`core.c:96-100`) | `bdwlan.elf` (+`.elf1/.elf2/.elf10`) | Raw ELF, no IE magic, no embedded board name — cannot serve unwrapped. Whether wrapping the payload works is unproven |
| `regdb.bin` | QMI file download (`qmi.c:2426`) | `regdb.bin` | Same name, exists. Format compatibility unproven |
| `caldata.bin` | calibration, only if `download_calib` | — | Not requested for WCN7850 (`hw.c:946`) |

**Variant selection.** ath12k's board_id comes from the firmware
target-cap response (`qmi.c:2254-2261`, default fallback `:2217`) —
not from DT. Samsung's DT board-id 3 selects the dtbo overlay; it is a
different namespace and must not be fed to ath12k. Which QMI board_id
pa1q's firmware reports, and which `bdwlan.elf` suffix (`""`, `1`, `2`,
`10`) it expects: **no evidence on disk. Explicit unknown.**

**CDZIF blobs are on disk now** (`~/dzif/vendor_ext/firmware/kiwi/`,
pre-existing extraction): `bdwlan.elf` and `regdb.bin` are byte-identical
to CZF1 (sha256 match); `amss20.bin` differs (6,451,264 vs 6,426,688
bytes; version `WLAN.HMT.2.0.c3-01013` vs CZF1's `c3-00424`; same entry
`0x17a4300`, same 24 LOAD paddrs, sizes drift from segment 12 on);
`phy_ucode20.elf` differs by hash. `fwparse.py` parses the CDZIF blobs
in the same shapes. No parser gap was proven this round, so
`fwparse.py` is unchanged.

## Not established (residuals)

- Blobs above are CZF1 when cited by size/hash; CDZIF equivalents exist
  at `~/dzif/vendor_ext/firmware/kiwi/` and differ as noted in the
  Linux section. Prefer CDZIF blobs for a CDZIF-based build.
- `bdwlan.elf1`, `.elf2`, `.elf10` also exist on disk; which board data
  a given pa1q board-id selects is unknown.
- `regdb.bin` record format: only the country-entry repetition at the
  head is observed. The parser refuses it; do not guess the rest.
- The ath12k file names (`amss.bin`, `m3.bin`, `board-2.bin`) vs stock
  (`amss20.bin`, `phy_ucode20.elf`, `bdwlan.elf`): mapping unproven.
- Bluetooth (`hmtbtfw20.tlv` etc.) is a separate firmware set using the
  same combo chip; out of scope here.

## Linux M2 upstream re-check (2026-12-13): 6.18.66 mainline

Read-only audit of `~/a71-mainline` (6.18.66, `Makefile:2-4`).
Supersedes the M1 downstream matrix above. Deltas only; unchanged
rows say so.

| Piece | 6.18 verdict | Delta vs M1 |
|---|---|---|
| ath12k WCN7850 PCI | present | unchanged: `WCN7850_DEVICE_ID 0x1107` (`pci.c:42`), table (`pci.c:48-50`), hw_rev case (`pci.c:1637`) |
| WCN7850 hw params | present | `hw.c:1405-1447`: dir `WCN7850/hw2.0` (`:1409`), `download_calib=false` (`:1447`) unchanged; new `.m3_loader = ath12k_m3_fw_loader_driver` in fw block (`hw.c:1408-1413`); `supports_suspend`/`supports_monitor` now true, P2P modes and `rfkill_pin=48` added — none blocking |
| PCIe RC binder for Sun | **present (M1 gap fixed)** | `sm8750.dtsi:3313-3315` declares `compatible = "qcom,pcie-sm8750", "qcom,pcie-sm8550"`; `pcie-qcom.c:2086` matches `qcom,pcie-sm8550`, so the driver binds via fallback (grep count for `sm8750` in the driver: 0). Board DT must still flip `status = "disabled"` (`sm8750.dtsi:3406`) to okay |
| ath12k Kconfig | changed | `ath12k/Kconfig:2-10`: `CRYPTO_MICHAEL_MIC` now `select` (`:5`, was `depends on` in 6.6); new `select PCI_PWRCTRL_PWRSEQ if HAVE_PWRCTRL` (`:10`). New optional `ATH12K_DEBUGFS` (`:36`), `ATH12K_COREDUMP` (`:54`). New `ATH12K_AHB` (`:18-22`, AHB/remoteproc chips) — not for PCI WCN7850 |
| amss load flow | changed | New API2 path: `firmware-2.bin` (`fw.h:9`), magic `QCOM-ATH12K-FW` (`fw.h:10`), IE types AMSS=2/M3=3 (`fw.h:15-16`), parsed in `fw.c:10,77-122`, mapped by `ath12k_fw_map` (`fw.c:157-167`, falls back to API1). `mhi.c:356-367`: container amss used in-memory (`fw_data/fw_sz`) if present, else old separate `amss.bin` `fw_image`. `fbc_download` still true (`mhi.c:384`) |
| `m3.bin` requirement | **unchanged in effect** | `qmi.c:3109-3127`: use container `m3_data` if present, else request `m3.bin` and hard-fail boot if missing (`qmi.c:3173-3178`). Loader-type split at `hw.h:136-138`; WCN7850 is driver-loaded. `phy_ucode20.elf` equivalence: still no evidence either way |
| `board-2.bin` | unchanged | IE magic check same (`core.c:421,429`; `hw.h:75`). Raw `bdwlan.elf` still cannot serve unwrapped |
| DT reads by ath12k | PCI path still ~zero | Only new read: optional `firmware-name` string (`core.h:1432`) inserting a subdir for non-board files — needs an endpoint `of_node`, which upstream `sm8750.dtsi` does not provide (plain `pcieport0` bridge at `:3448`, no wifi endpoint node). Other hits are AHB-only (`ahb.c:861,1067`) and multi-device WSI grouping (`core.c:1852`), neither on pa1q |
| CNSS/wlan reserved memory in DT | absent upstream | zero `cnss` hits in `sm8750.dtsi`; `reserved-memory` at `:303` has no wlan region. Matches ath12k ignoring DT memory regions |
| Firmware files on disk | still absent | `find` over `~/a71-mainline` and `~/root-my-galaxy-s931b`: no `m3.bin`, no `board-2.bin`, no `board.bin`. a71-mainline ships no firmware dir |

**Config deltas for the BUILD owner.** Repo `harness/linux/pa1q.config:50,65-72`
already sets `PCIE_QCOM=y`, `CFG80211=y`, `MAC80211=y`, `ATH12K=y`,
`MHI_BUS=y`, `QRTR=y`, `QRTR_MHI=y`. Against 6.18 no new mandatory
symbols appear: `CRYPTO_MICHAEL_MIC` and `QCOM_QMI_HELPERS` now arrive
purely via ATH12K selects (`ath12k/Kconfig:5-6`; pinning optional),
`PCI_PWRCTRL_PWRSEQ` auto-selects under `HAVE_PWRCTRL` (`:10`).
Deliberately do **not** set `ATH12K_AHB`. Citation line shifts vs M1:
`QCOM_QMI_HELPERS` at `drivers/soc/qcom/Kconfig:127` (was 113),
`CRYPTO_MICHAEL_MIC` at `crypto/Kconfig:938` (was 1023), `PCIE_QCOM`
at `drivers/pci/controller/dwc/Kconfig:294` (was 268; extra selects
`PCIE_QCOM_COMMON`/`PCI_HOST_COMMON`/`PCI_PWRCTRL_SLOT` at `:300-302`
are automatic).

**Updated blockers.** PCIe binder: gone. Remaining: (1) m3 payload
source — no `m3.bin` on disk, `phy_ucode20.elf` equivalence unproven;
(2) `board-2.bin` packaging and the still-unknown QMI board_id ->
`bdwlan.elf` suffix mapping; (3) BUILD choice between separate files
and a wrapped `firmware-2.bin`; (4) board DT enabling `pcie0`.
`fwparse.py` unchanged: no parser gap proven (IE wrapping is BUILD
packaging; segment extraction by paddr already works).
