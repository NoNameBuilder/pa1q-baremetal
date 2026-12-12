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

## Not established (residuals)

- CDZIF's own vendor partition was not extracted (the AP is a 30 GB
  tar); the blobs above are CZF1's. Chip identity is cross-proven three
  ways (CDZIF dtbo `0x1107`, ath12k `0x1107`, CZF1 `7850` strings), but
  blob-for-blob identity between CDZIF and CZF1 is unproven.
- `bdwlan.elf1`, `.elf2`, `.elf10` also exist on disk; which board data
  a given pa1q board-id selects is unknown.
- `regdb.bin` record format: only the country-entry repetition at the
  head is observed. The parser refuses it; do not guess the rest.
- The ath12k file names (`amss.bin`, `m3.bin`, `board-2.bin`) vs stock
  (`amss20.bin`, `phy_ucode20.elf`, `bdwlan.elf`): mapping unproven.
- Bluetooth (`hmtbtfw20.tlv` etc.) is a separate firmware set using the
  same combo chip; out of scope here.
