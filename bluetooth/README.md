# pa1q Bluetooth: what the shipped firmware proves, and what is missing

Host-side groundwork only: no phone was touched, no partition was read
beyond files already on disk, and nothing here brings the radio up. The
claim in `docs/pa1q.md` (M5, "Bluetooth (WCN7850)") was unverified until
this pass. The chip checks out; the HCI transport does not match the
path the existing XNU BT code assumes, and that mismatch is the main
finding below.

## Verdict

| Question | Answer |
|---|---|
| Chip | **Qualcomm WCN7850-family combo** — platform codename "kiwi", BT firmware codename "hamilton"; `bt_nvm_loading.xml` tags the chipset **WCN7851** |
| WLAN sibling | PCIe device `0x1107` (see `wifi/README.md`); BT is not a PCIe endpoint of its own |
| BT power | `btpower.ko` platform driver, `compatible = "qcom,kiwi"` on node `bt_kiwi` — rails and GPIOs below |
| BT HCI transport (stock Android) | **Connectivity Proxy**: a `glinkpkt` channel `bt_cp_ctrl` to the ADSP. The mainline UART-serdev path ships in GKI but is **not instantiated** on this board (no DT child anywhere, `hci_uart` not in `modules.load`) |
| Firmware | TLV set: `hmtbtfw20.tlv` (patch, type 1) + `hmtnv20.b20` / `b39` / `b3c` (NVM, type 2, 98 tags each), plus `bt_nvm_loading.xml` runtime tag patches |
| XNU 12377.141.1 hakios | A complete UART-H4 BT stack exists in that tree but nothing of it is wired for pa1q, and its transport assumption contradicts the stock CP evidence (see gap) |

## Evidence

**Chip identity.** Three independent strings agree: `bt_nvm_loading.xml:13`
`<Chipset value="WCN7851"/>` (target `Next_E3_HMT` at `:15`);
`vendor_a/build.prop:399` `persist.vendor.qcom.bluetooth.soc=hamilton`;
and the build string inside both firmware blobs,
`BTFW.HAMILTON_C.2.0.1-00353-PATCHZ-2.90463.38` (patch at file offset
`0x3b4` and `0x40bac`; NVM tag 1 at `0x10`). The AIDL HAL service
(`vendor_a/bin/hw/android.hardware.bluetooth@aidl-service-qti`) reads
that soc property at `0x3a84` and carries the codename list including
`kiwi` (`0x38d4`), `hamilton` (`0x3931`) and `wcn7850` (`0x3cae`).

**Power wiring (PA1Q overlay, `dtbo.img` entry 37, fragment@140).**
Node `bluetooth: bt_kiwi`, `compatible = "qcom,kiwi"`, sits on `&soc`
with no UART and no serdev child:

- `qcom,bt-reset-gpio = <&pm8550ve_f_gpios>, <3 0>` (the same pin the
  CNSS node calls `qcom,bt-en-gpio`, fragment@131);
  `qcom,bt-sw-ctrl-gpio = <&tlmm>, <0x12 0>` (gpio 18);
  `qcom,wl-reset-gpio = <&tlmm>, <0x10 0>` (gpio 16, shared with WLAN en).
- Seven RPMh rails, each with a `<min_uV max_uV load_uA …>` config:
  bt-vdd18-aon `&L3F` `<0x1b7740 0x1b7740 …>` (1.8 V),
  bt-vdd12-io `&L2F` `<0x124f80 0x124f80 …>` (1.2 V),
  bt-ant-ldo `&L6K`, bt-vdd-aon and bt-vdd-rfaOp8 both `&S1D`
  `<0xdfa20 0x10c8e0 …>`, bt-vdd-rfa1 `&S7I` `<0x1414a0 0x147260 …>`,
  bt-vdd-rfa2 `&pm_v8g_s3` `<0x1c7140 0x1e8480 …>`.
- Pinctrl states are named `bt_uwb_en` and `sw_ctrl`; the CNSS sibling
  node (fragment@131) carries `supported-ids = <0x1107>` for the WLAN
  half of the same combo part.

`btpower.ko` (128,472 bytes, `vermagic …S931BXXUACZF1`) is the driver
for this node: `compatible` string `qcom,kiwi` at file offset `0x67e0`,
depends on `qcom_aoss, pinctrl-msm, rfkill`, and it is in
`vendor_dlkm/lib/modules/modules.load` (lines 350 and 437). It exports
`btpower_register_slimdev` / `btpower_get_chipset_version` and registers
an rfkill switch; it moves no HCI bytes.

**Transport: CP, not UART serdev.** The negative evidence is total:
the string `wcn7850-bt` occurs **zero** times in every shipped DT
checked — all 19 `vendor_boot-dtbs/*.dts`, the full decompressed
20 MiB `dtbo.img` (all 56 entries), and the FDTs inside
`partitions/vm-bootsys_a`. `hci_uart.ko` in `system_dlkm` does carry
the alias `of:N*T*Cqcom,wcn7850-bt` (and `btqca.ko` carries no OF
aliases), and CDZIF's `stock.config:1579-1626` builds
`CONFIG_BT_QCA=m` / `CONFIG_BT_HCIUART=m`, but neither `hci_uart.ko`,
`btqca.ko` nor `bluetooth.ko` appears in either `modules.load`, and
with no serdev DT child nothing would bind them. Remaining UART
evidence is generic template residue: `init.qcom.rc` chowns
`/dev/ttyHS0` and `/sys/module/hci_uart/parameters/…` in the same
block that touches dead modules (`hci_smd`, `radio_iris_transport`,
`msm_serial_hs.0`).

The positive CP evidence: the Sun base DTB defines, under
`qcom,glinkpkt` (`dtb08.dts:1037`), a channel node
`qcom,glinkpkt-xpan_control` at `dtb08.dts:1140-1144` with
`qcom,glinkpkt-edge = "adsp"` and channel/device name `bt_cp_ctrl`.
`vendor_file_contexts:1763` labels `/dev/bt_cp_ctrl` as
`hci_attach_dev` — the same label as `/dev/ttyHS0` (`:1636`) and
`/dev/btfmcodec_dev` (`:1836`) — and the HAL reads
`persist.vendor.qcom.bluetooth.is_cp_supported` (offset `0x3c46`),
logs `Connectivity Proxy supported on this platform` (`0x3f90`), and
writes the CP status into the btfmcodec driver (`/dev/btfmcodec_dev`
at `0x3af5`, `/dev/btpower` at `0x3bd2`).

One UART is enabled on pa1q and is not bound to BT: the overlay adds
`qcom,qup_hsuart@a9c000` (fragment@114, `qcom,msm-geni-serial-hs`,
reg `0xa9c000 0x4000`, IRQ `0x243`, status ok) with only TX/RX pins
— gpio62 `qup1_se7_l2`, gpio63 `qup1_se7_l3` (fragment@115), no CTS/RTS.
In the Sun base the same engine is the `qcom,geni-debug-uart`
(`serial0`). Its purpose on pa1q is unproven; nothing in the shipped
DT ties it to the `bt_kiwi` node.

**Firmware blobs (CZF1 vendor image, closest on disk).**

| File | Size | SHA-256 (head) | Shape |
|---|---|---|---|
| `hmtbtfw20.tlv` | 266,052 | `3493f6f7002df993…` | type 1, declared length 266,048 = file − 4 |
| `hmtnv20.b20` | 9,610 | `6aacc9c0df05a03e…` | type 2, 98 tags, declared length 9,606 |
| `hmtnv20.b39` | 9,610 | `37f0febc4359924d…` | type 2, 98 tags |
| `hmtnv20.b3c` | 9,658 | `e9f897f17d8d4212…` | type 2, 98 tags (tag 178 is 140 B vs 92 B) |

The patch header reads: total_size 266,016, data_length 265,980,
format_version 1, signature 0, **download_mode 3** (no per-segment
answers), product_id `0x0019`, rom_build `0x0200`, patch_version
`0x7c95`, entry 0. Linux's `btqca.c` names this chip's files exactly
this way — `"qca/hmtbtfw%02x.tlv"` for `QCA_WCN7850` (`btqca.c:870-872`)
and `"hmtnv"` + board-id suffix for the NVM (`btqca.c:935-937`, format
built at `:771-801`) — and sends the patch file verbatim in ≤243-byte
EDL segments. Note `data_length` ends 44 bytes before the declared
length; btqca's send loop runs over the whole file size regardless, so
the tail is sent too, but its role is not established here.

NVM tag 2 (the BD address, `btqca.h:32`) holds `ad5a00000000` in all
three variants — placeholder-shaped. The real address source on stock
is `/mnt/vendor/efs/bluetooth/bt_addr` (`ro.bt.bdaddr_path` in
`init.qcom.rc`; the HAL reads the same path at `0x3f0c`), which a
bare-metal boot does not have. Tags 17 (HCI transport params) and 27
(deep sleep) are the ones `btqca.c:452-479` rewrites for UART sleep and
baud rate; their meaning over CP is unknown.

`bt_nvm_loading.xml` (11,661 bytes) then patches nine NVM tags at load
time: 36 (60 B), 83 (15 B), 86, 87 (160 B, `entire`), 95 (204 B),
205 (56 B), 206 (88 B), 217 (80 B, `entire`), 220 (228 B). Every length
matches the same tag in all three NVM blobs except tag 86, whose XML
length is `0` with `88` commented out — a no-op as shipped. The three
NVM variants differ in exactly 13 tags (35, 36, 178, 213, 214, 220,
228, 233–238); which board-id selects which file on pa1q is not
established (btqca reads the id from the controller over EDL).

## XNU gap (12377.141.1 hakios tree, and the pa1q build)

- **The pa1q kernel build contains no BT code at all.** The device
  package (`pa1q-kernel-build/device/board.toml`) lists eleven
  components, none of them BT; its configs and patch series mention
  bluetooth nowhere. This repo's `board/pa1q-overlay.dts` and `adt/`
  carry no `bluetooth`, `bt_kiwi` or `bt_cp` node — the power wiring
  above exists only in Samsung's overlay, not in ours.
- **The hakios tree has the bluetoothd-facing plumbing, target-proven
  only against its own OS.** `iokit/Kernel/BoardBluetooth.cpp:2-8`
  publishes the `marconi-bt`/`bluetooth` registry service with
  `transport-encoding` 3 (H4BC) and the MAC from
  `/chosen mac-address-bluetooth0`; `bsd/dev/board/bt_host.c` (879
  lines) serves `com.apple.uart.sk.bluetooth` and a Skywalk channel;
  `bsd/sys/board/bt.h:12-23` is the small backend vtable
  (`send`/`receive`/`kick`) a transport driver plugs into. All of this
  was written against the hakios target's bluetoothd (header notes
  Darwin 27); the pa1q build targets iPadOS 17.7.11, whose bluetoothd
  expectations are unverified here.
- **Its two controller drivers both assume a UART.** `bt_uart.c`
  (974 lines) is generic over a `bluetooth {}` DT node but refuses to
  run without one (`bt_uart.c:961,968`), and the pa1q ADT has none.
  `bt_wcn6750.c` (1,578 lines) hardcodes the redwood wiring — SE7 at
  `0x99c000`, pins 28–31, SPI 608 (`bt_wcn6750.c:5-8,78,80`) — and the
  WCN6750 firmware names `msbtfw%02x.mbn`/`.tlv` + `msnv%02x.bin`
  (`bt_wcn6750.c:1187-1203`). pa1q's SE7 sits at `0xa9c000` with
  2-wire pins and no serdev child, so neither driver has anything to
  bind to as shipped.
- **The EDL packet logic transfers; the transport does not.** The
  pure builders in `bsd/dev/board/bt_qca.h` (243-byte segments,
  opcode `0xFC00` sub-command `0x1E`, download-mode handling at
  `:13-16,28-31,41-44`) are exactly what a WCN7850 TLV download needs,
  and `bt_hci.h` holds the H4 shim bluetoothd expects. But a grep for
  `bt_cp` / `glinkpkt` over `bsd/dev/board/` and `iokit/Kernel/` in the
  hakios tree finds **no CP client at all**. If CP is the only HCI
  path this hardware exposes — which the stock DT evidence says it
  is — the missing piece is a glinkpkt backend behind
  `board_bt_controller`, plus whatever packetisation the ADSP side of
  `bt_cp_ctrl` expects. That framing is *not* established by anything
  on disk here: the library that opens `/dev/bt_cp_ctrl` on stock
  (`libbt-vendor`) is absent from the CZF1 extraction.
- **Power and firmware selection are pa1q-specific work.** The
  `bt_kiwi` rails/GPIOs above must be encoded in the pa1q ADT and
  driven (the redwood rail set in `bt_wcn6750.c:10-13` does not match);
  the NVM file must be chosen by board-id (`b20`/`b39`/`b3c` — source
  of the id over CP unknown); the nine `bt_nvm_loading.xml` tag
  patches must be applied by *something* (applier unknown); and the
  MAC must come from somewhere other than the placeholder tag 2.

## What landed here

- `btparse.py` — strict parser/extractor for the two shipped TLV
  shapes: bounds-checks the patch header and every NVM tag, requires
  the declared length to fill the file exactly, prints the header
  fields, tag table and the `BTFW.` build strings, and with
  `--extract DIR` writes the patch data (`patch-data.bin`) or each
  NVM tag's payload (`tagNNN-<off>.bin`). On the real CZF1 blobs it
  parses all four files clean (fields and tag counts above) and
  refuses `bt_nvm_loading.xml` by name (unknown TLV type), as it
  refuses ELF `.mbn` patches.
- `test-btparse.py` + `test.sh` — synthetic fixtures in both shipped
  shapes plus the type-4 wrapped NVM set, byte-exact extraction
  checks, and named refusals for every truncation class. Run:
  `bluetooth/test.sh`. Like `wifi/test.sh` it is not yet wired into
  `test-all.sh`; that wiring is left to the main session.

## Future milestones

1. Obtain `libbt-vendor` (CDZIF vendor extraction) and confirm the CP
   open path, packet framing, and who downloads `hmtbtfw20.tlv` /
   applies `bt_nvm_loading.xml` on stock.
2. Characterise the ADSP side of `bt_cp_ctrl` (glinkpkt packet format
   the `xpan_control` channel expects).
3. Encode the `bt_kiwi` power wiring and a MAC source in the pa1q ADT;
   bring up the rail/GPIO sequence.
4. Implement the CP backend behind `board_bt_controller`, reusing the
   `bt_qca.h` EDL builders for the TLV download and board-id NVM pick.
5. Verify the iPadOS 17.7.11 bluetoothd accepts the H4BC service
   surface (`BoardBluetooth.cpp` assumptions re-checked).

## Not established (residuals)

- CDZIF's own vendor partition was not extracted; the blobs and HAL
  above are CZF1's. Chip identity is cross-proven (CDZIF dtbo +
  `stock.config` + CZF1 strings), blob-for-blob identity is not.
- The CP channel's framing, and whether the AP or the ADSP downloads
  the BT patch, are unproven — `libbt-vendor` is the missing witness.
- The pa1q HSUART at `0xa9c000` (2-wire) has no established consumer.
- Board-id → NVM-file mapping, the XML applier, and the 44-byte tail
  after the patch `data_length` are all unknown. Do not guess them.

## Linux tree (android15-6.6): presence/gap matrix

Checked over `/home/signalss/pa1q-kernel/android15-6.6` (read-only),
against the stock evidence above. Line numbers are in that tree.

| Piece | In-tree? | Evidence | Match to pa1q stock |
|---|---|---|---|
| UART HCI (`hci_qca` serdev) | **Yes**, complete WCN7850 support | compatible `qcom,wcn7850-bt` (`hci_qca.c:2619`), soc data (`:2095-2107`), binding lists it (`qualcomm-bluetooth.yaml:28-29`). Only registration path is `hci_uart_register_device` (`hci_qca.c:2340`) — a serdev UART child is mandatory | **No.** No such DT child on pa1q; SE7 HSUART is 2-wire with no binding |
| BT over PCIe | **No driver** | `QCA_WCN7850` exists only in `btqca.c/h` + `hci_qca.c`. The 0x1107 PCIe device is WLAN-only (`ath12k/pci.c:40,44`). Sole PCIe BT HCI in-tree is Broadcom BCM4377 (`drivers/bluetooth/Kconfig:290`) | No — stock BT is internal to the combo, reached via CP |
| SMD HCI (`btqcomsmd`) | Yes, but legacy WCNSS-era | Compatible `qcom,wcnss-bt` only (`btqcomsmd.c` of_match), parent must be a `wcnss_ctrl` device, channels `APPS_RIVA_BT_ACL/CMD` over SMD rpmsg. Setup is HCI Reset only — firmware loading is `wcnss_ctrl`'s job, BD address from DT | No — wrong chip generation, wrong transport (SMD, not glinkpkt) |
| Connectivity Proxy / glinkpkt HCI | **Absent** | Zero `bt_cp` hits under `drivers/`. GLINK *transports* exist (`drivers/rpmsg/qcom_glink_native.c`, `qcom_glink_smem.c`; `RPMSG_QCOM_GLINK` at `drivers/rpmsg/Kconfig:43`) and `rpmsg_char` (`:9`), but there is no glinkpkt char port and no HCI driver over glink. Stock runs vendor `glink_pkt.ko` (`compatible = "qcom,glinkpkt"`, creates `/dev/<dev-name>`) — not in this tree; CDZIF `stock.config` sets no `RPMSG_QCOM_GLINK*`/`RPMSG_QCOM_SMD` either (only `RPMSG=y`, `RPMSG_CHAR=y` at `:5872-5873`) | **This is the gap**: the stock path has no in-tree counterpart |
| EDL firmware download (`btqca`) | **Yes**, complete for WCN7850 | Patch name `qca/hmtbtfw%02x.tlv` (`btqca.c:870-872`); `request_firmware` + whole-file send in ≤243 B segments (`:604,658-676`); TLV check incl. tag 17/27/2 rules (`:397-484`). No serdev references in `btqca.c` — it works on `struct hci_dev` only, so the logic is portable to a future CP-backed `hci_dev`; the UART wrapper (`qca_uart_setup`, called at `hci_qca.c:1937`) interleaves baud-rate/IBS steps CP does not need | Matches the blobs in `btparse.py`'s inventory (parser is stricter: btqca tolerates trailing <12 B and declared-length < file size; shipped blobs fill exactly, so no parser gap was found) |
| NVM board-id selection | **Yes**, in `btqca` | Board id read over EDL (`0xFC00`/`0x23`) at `btqca.c:227-268`, after patch download (`:888-889`); name built as `hmtnv%02x.b%02x` (`:771-803,935-937`) → on-disk `b20`/`b39`/`b3c` are bid `0x20`/`0x39`/`0x3c`; fallback `hmtnv%02x.bin` (`:304-323,626-635`). `rom_ver` comes from the controller's version response (`:828-833`), not the file | Mechanism present; **which bid a pa1q unit reports is still unknown**, and bid-read over CP is unproven |
| Power (`btpower`/`qcom,kiwi`) | **Absent** | Zero hits for `qcom,kiwi` in `drivers/` and bindings. In-tree shape is `hci_qca` serdev power: six supplies `vddio/vddaon/vdddig/vddrfa0p8/vddrfa1p2/vddrfa1p9` with loads 5/26/126/102/257/302 mA (`hci_qca.c:2097-2104`), `enable` GPIO optional, `swctrl` GPIO **required** for 7850 (`:2312-2332`); supply/GPIO names per `qualcomm-bluetooth.yaml:31-93` | Stock `bt_kiwi` has **seven** differently-named rails (incl. `bt-ant-ldo`, no `vdddig`-style split) — mapping must be authored from the overlay, not copied |
| pa1q DT node | **Absent** | No sun/pa1q DTS in-tree; the only `*-bt` example is WCN6855 on x13s (`sc8280xp-lenovo-thinkpad-x13s.dts:1110-1129`) | Stock DT carries the `bt_kiwi` power node only; an in-tree-style serdev node would be new invention, not restoration |

**Config symbols for the BUILD owner** (stock CDZIF values in
brackets, Kconfig citations in-tree):

- Core + QCA library: `CONFIG_BT` [`=m`], `CONFIG_BT_QCA` [`=m`;
  tristate, selects `FW_LOADER` — `drivers/bluetooth/Kconfig:18`].
  Firmware root is `qca/` → `/lib/firmware/qca/hmtbtfw20.tlv`,
  `hmtnv20.bXX`.
- UART path (only if a serdev node is ever authored):
  `CONFIG_BT_HCIUART` [`=m`; `Kconfig:104`], `CONFIG_BT_HCIUART_SERDEV`
  [`=y`, default y; `:119`], `CONFIG_BT_HCIUART_H4` [`=y`; `:124`],
  `CONFIG_BT_HCIUART_QCA` [`=y`, selects `BT_QCA`+H4; `:239-244`],
  `CONFIG_BT_HCIUART_LL`/`_BCM` [`=y`], plus `SERIAL_DEV_BUS` and
  `CONFIG_SERIAL_QCOM_GENI` (`drivers/tty/serial/Kconfig:898`).
- SMD path (legacy, not recommended for pa1q): `CONFIG_BT_QCOMSMD`
  (`Kconfig:436`, needs `RPMSG` + `QCOM_WCNSS_CTRL`
  `drivers/soc/qcom/Kconfig:255`), `CONFIG_RPMSG_QCOM_SMD`
  (`drivers/rpmsg/Kconfig:67`).
- CP path (future driver): `CONFIG_RPMSG_QCOM_GLINK`
  (`drivers/rpmsg/Kconfig:43`) with a transport —
  `CONFIG_RPMSG_QCOM_GLINK_SMEM` (`:57`, needs `MAILBOX`+`QCOM_SMEM`)
  or native mailbox glink — and `CONFIG_RPMSG_CHAR` (`:9`, stock `=y`)
  if the userspace-chardev shape is chosen. Writing the glinkpkt HCI
  driver itself is new work; nothing in-tree binds `bt_cp_ctrl`.
