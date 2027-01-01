-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- What all Turing Pi 2 revisions share, and the helpers the revision
-- modules (board/v2_4.lua, board/v2_5.lua) build their profile with.
-- Source: BMC-Firmware tp2bmc/board/tp2bmc/sun8i-t113s-turing-pi2-v2.{4,5}.dts
-- and bmcd hal/power_controller.rs, hal/pin_controller.rs.

local common = {
  nodes = 4,
  -- regulator-output (userspace consumer), "enabled" | "disabled"
  regulator = "/sys/bus/platform/devices/node%d-power/state",
  -- line on the "nodes" gpio-aggregator chip, logical value 1 = enabled
  -- (the active-low inversion is done by the aggregator, as in bmcd)
  en_line = "node%d-en",
  -- bmcd: wait between regulator and enable line
  settle_ms = 100,
  -- link of the node's switch port, "1" = up; drops once a module is off
  link = "/sys/class/net/node%d/carrier",
  -- the node consoles on the BMC: the same on v2.4 and v2.5 (DTS aliases
  -- serial1..4), set to the node's speed (state: nodeN_serial_speed, else
  -- baud: what an RK1 and a CM4 use) raw, no echo, by board sync
  console = { tty = "/dev/ttyS%d", baud = 115200 },
  -- the switch's uplink ports, bridged with node1..4 in sw0 (metrics)
  uplinks = { "ge0", "ge1" },
  -- power shutdown: en is the RK1's power button, a falling edge starts a
  -- clean shutdown (measured on an RK1: poweroff after 2.7 s, link down after
  -- 4.2 s); then wait for the link to drop, settle, switch the rail off
  shutdown = { press_ms = 1000, timeout_ms = 60000, settle_ms = 1000, poll_ms = 250 },
  -- power reset: how long the rail stays off, so the module really loses
  -- its supply (bulk capacitors) before it is switched on again
  reset = { off_ms = 2000 },
  -- node msd, as bmcd does for "tpi advanced msd": the module boots from
  -- USB; by USB vendor:product, boot = the module waiting for its loader,
  -- disk = the USB device its storage hangs off once loaded:
  --  RK1: maskrom 2207:350b; rkdeveloptool db the RK1 storage gadget if it
  --       is there (make input/turingpi2-alpine.RK1.mass-storage-
  --       gadget64.bin): Linux exports each RK1 block device (1d6b:0104),
  --       as the CM4 one; else the SPL loader (usbplug) makes it a Rockusb
  --       device (2207:350b again), the rockusb kernel module a block device
  --  CM4: 0a5c:2711, rpiboot boots usbboot's mass-storage-gadget64 if its
  --       bootfiles.bin (gadget_dirs) is there: Linux exports each CM4 block device
  --       (0a5c:0104); else bootcode4.bin/start4.elf (the legacy msd
  --       firmware, as rustpiboot), the VideoCore shows the eMMC as USB
  --       storage (0a5c:0001)
  --  CM5: 0a5c:2712, the same storage gadget built for the BCM2712
  --       (gadget_dirs); no legacy
  --       msd firmware for it
  --  ORIN: Jetson Orin NX / Orin Nano (Tegra234) in RCM, 0955:7x23 (the
  --       variant by the id); l4tboot sends the ORIN storage gadget of the
  --       variant (make input/turingpi2-alpine.ORIN.storage-gadget.tar):
  --       L4T's firmware and kernel, the RK1 gadget's /init: the same
  --       interface, 1d6b:0104 (told from the RK1 one by its soc=); no
  --       fallback. A failed load lets the module boot its own OS (from its
  --       QSPI flash), which mounts the disks: switched off then
  usbboot = {
    -- node_name: what the node calls the disk (the gadget names its own)
    { name = "rockusb", boot = { "2207:350b" }, disk = { "2207:350b", "1d6b:0104" }, tool = "rkdeveloptool",
      -- the RK1 storage gadget: a disk per RK1 block device, its name in
      -- the inquiry string; type, SoC, memory in its configuration string
      named = { "1d6b:0104" },
      node_name = "mmcblk0",
      type = "RK1",
      loader = "/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin", env = "BMCLI_RK_LOADER",
      -- the storage gadget (gadget_dirs): preferred if present,
      -- BMCLI_RK1_GADGET="" uses the usbplug loader
      gadget_env = "BMCLI_RK1_GADGET",
      -- inventory with the usbplug loader: rkdeveloptool rci/rfi, only while
      -- the kernel driver is unbound from the interface (else "creating comm
      -- object failed"); no RAM, no serial
      driver_dir = "/sys/bus/usb/drivers/rockusb",
      -- by rkdeveloptool rci, by the gadget's soc=
      chips = { ["38 38 35 33"] = { chip = "RK3588", type = "RK1" }, RK3588 = { chip = "RK3588", type = "RK1" } } },
    { name = "rpiboot", boot = { "0a5c:2711", "0a5c:2712" }, disk = { "0a5c:0001", "0a5c:0104" }, tool = "rpiboot",
      -- usbboot mass-storage-gadget64: a disk per CM4 block device, its name
      -- in the inquiry string (vendor + product)
      named = { "0a5c:0104" },
      node_name = "mmcblk0",
      -- inventory: the gadget's configuration string carries the board
      -- revision code (type, RAM), its serial string the CM4 serial
      type = "CM4",
      loader = "/opt/rpiboot/share/rpiboot/msd", env = "BMCLI_RPIBOOT_DIR", timeout_s = 60,
      -- the storage gadget (gadget_dirs) by the boot device: preferred if present;
      -- rpiboot -d <run_dir>/<dir>, its bootfiles.bin a link to it; the
      -- gadget's env "" uses the legacy firmware (CM4 only: legacy = false
      -- refuses without the gadget)
      gadgets = {
        ["0a5c:2711"] = { type = "CM4", dir = "rpiboot-msg64", env = "BMCLI_CM4_MSG64" },
        ["0a5c:2712"] = { type = "CM5", dir = "rpiboot-msg64.CM5", env = "BMCLI_CM5_MSG64", legacy = false },
      } },
    { name = "tegrarcm", boot = { "0955:7323", "0955:7423", "0955:7523", "0955:7623",
        "0955:7e19", "0955:7f21", "0955:7c18" },
      disk = { "1d6b:0104" }, named = { "1d6b:0104" }, tool = "l4tboot",
      node_name = "nvme0n1",
      type = "ORIN",
      -- the variant by the RCM id (NVIDIA's nvautoflash.sh), its gadget dir
      -- <dir>/ORIN/storage-gadget.<variant>.usbboot/ (gadget_dirs; l4tboot
      -- -C, its rcmbootcmd.txt), BMCLI_ORIN_GADGET: that dir for any variant
      variants = { ["0955:7323"] = "NX16", ["0955:7423"] = "NX8", ["0955:7523"] = "NANO8", ["0955:7623"] = "NANO4" },
      -- older Jetsons in the same slot (T194, T210, T186): no gadget
      unsupported = { ["0955:7e19"] = "Jetson Xavier NX", ["0955:7f21"] = "Jetson Nano",
        ["0955:7c18"] = "Jetson TX2 NX" },
      gadget_name = "storage-gadget.%s.usbboot", gadget_env = "BMCLI_ORIN_GADGET",
      -- l4tboot: ~5 s; the gadget's disks ~15 s after it (firmware, UEFI,
      -- kernel, NVMe; the board's disk timeout, 30 s)
      timeout_s = 60,
      -- a failed load or no disks: switch the node off (it would boot its OS)
      off_on_fail = true,
      chips = { TEGRA234 = { chip = "TEGRA234", type = "ORIN" } } },
  },
  -- the USB boot images (make output/turingpi2-alpine.mmc-data.seed.tar.zst), by
  -- type (RK1, CM4, CM5; ORIN: a dir per variant, see tegrarcm) and name:
  -- storage-gadget (msd, inventory), netgrub
  -- (node boot netgrub), <dir>/<type>/<name>.usbboot.bin, in the type's dir
  -- next to its OS images (/mmc/RK1); the first dir that has it, the user's
  -- copy on the eMMC before the image's; ".bin": rkdeveloptool db takes a
  -- file as a loader only with ".bin" in its name, else it parses it as an
  -- RKFW update image ("Opening loader failed"). The storage gadget's name
  -- before 12/2026, <old dir>/<type>.storage-gadget.usbboot.bin, is still
  -- found (gadget_old_dirs, by the index of gadget_dirs)
  gadget_dirs = { "/mmc", "/opt/bmcli/lib" },
  image_name = "%s/%s.usbboot.bin",
  gadget_old_dirs = { "/mmc/TP2", "/opt/bmcli/lib" },
  gadget_old_name = "%s.storage-gadget.usbboot.bin",
  image_types = { "RK1", "CM4", "CM5", "ORIN" },
  run_dir = "/run/bmcli", run_env = "BMCLI_RUN_DIR",
  -- written by the kexec-load hook (etc/conf.d/kexec-load) into the DT it
  -- hands over: the epoch second the kexec was loaded; U-Boot's DT never
  -- has it, so it tells a kexec boot from one by U-Boot
  kexec_marker = "/proc/device-tree/chosen/bmc-kexec",
  usb_devices = "/sys/bus/usb/devices",
  block = "/sys/block",
  leds = {
    power = { "/sys/class/leds/fp::power/brightness", "/sys/class/leds/fp:sys/brightness" },
    status = { "/sys/class/leds/fp::status/brightness", "/sys/class/leds/fp:reset/brightness" },
  },
}

local function profile(extra)
  local p = {}
  for k, v in pairs(common) do p[k] = v end
  for k, v in pairs(extra) do p[k] = v end
  return p
end

-- node msd, the same on all revisions (measured on v2.4, 12/2026)
local usb_common = {
  -- the USB boot pin per node ("nodes" aggregator; RK1: maskrom)
  boot_line = "node%d-rpiboot",
  -- settle_ms: off before the USB boot, only if msd switched the node off
  -- (a cold boot reads the boot pin; measured 12/2026 on v2.4: 0 ms is
  -- too short for RK1 and CM4, 250 ms works, 500 ms for a margin; bmcd
  -- used 2000 ms); the boot pin is held after power
  -- on until the USB boot device is there (boot_hold_ms: dry run only,
  -- nothing to wait for there),
  -- then waiting for the USB device, the disks
  settle_ms = 500, boot_hold_ms = 1000, enum_timeout_ms = 15000, disk_timeout_ms = 30000,
  poll_ms = 250,
  -- disks: a storage gadget brings one mass storage interface per disk
  -- (with UAS: one, the number of its LUNs in the configuration string,
  -- luns=), bmcli waits for that many; otherwise (unknown count) after the
  -- first disk until the list is unchanged disk_settle_ms
  disk_settle_ms = 1500,
  -- usb-storage's scan delay (s), 0 while msd starts, then restored (uas,
  -- the storage gadgets' UAS function, scans at once)
  delay_use = "/sys/module/usb_storage/parameters/delay_use",
  -- the mdev hook linking the disks as /dev/nodeN/<name>: msd waits up
  -- to link_timeout_ms for the links of the whole disks, if it is there
  link_hook = "/etc/mdev.d/node-storage", link_timeout_ms = 3000,
}

local function usb(extra)
  local u = {}
  for k, v in pairs(usb_common) do u[k] = v end
  for k, v in pairs(extra) do u[k] = v end
  return u
end

return { common = common, profile = profile, usb = usb }

-- vim: ts=2 et sw=2 ft=lua
