-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Board profiles: everything that differs between Turing Pi 2 revisions is
-- data in here, the logic in ops.lua does not branch on the revision.
-- Source: BMC-Firmware tp2bmc/board/tp2bmc/sun8i-t113s-turing-pi2-v2.{4,5}.dts
-- and bmcd hal/power_controller.rs (sequencing, latch shadow layout).

local board = {}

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
  --       is there (make output/turingpi2-alpine.RK1.mass-storage-
  --       gadget64.bin): Linux exports each RK1 block device (1d6b:0104),
  --       as the CM4 one; else the SPL loader (usbplug) makes it a Rockusb
  --       device (2207:350b again), the rockusb kernel module a block device
  --  CM4: 0a5c:2711, rpiboot boots usbboot's mass-storage-gadget64 if its
  --       bootfiles.bin (make output/turingpi2-alpine.CM4.mass-storage-
  --       gadget64.bin) is there: Linux exports each CM4 block device
  --       (0a5c:0104); else bootcode4.bin/start4.elf (the legacy msd
  --       firmware, as rustpiboot), the VideoCore shows the eMMC as USB
  --       storage (0a5c:0001)
  usbboot = {
    -- node_name: what the node calls the disk (the gadget names its own)
    { name = "rockusb", boot = { "2207:350b" }, disk = { "2207:350b", "1d6b:0104" }, tool = "rkdeveloptool",
      -- the RK1 storage gadget: a disk per RK1 block device, its name in
      -- the inquiry string; type, SoC, memory in its configuration string
      named = { "1d6b:0104" },
      node_name = "mmcblk0",
      type = "RK1",
      loader = "/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin", env = "BMCLI_RK_LOADER",
      -- preferred if present, BMCLI_RK1_GADGET="" uses the usbplug loader
      gadget_bin = "/mmc/RK1/turingpi2-alpine.RK1.mass-storage-gadget64.bin",
      gadget_env = "BMCLI_RK1_GADGET",
      -- inventory with the usbplug loader: rkdeveloptool rci/rfi, only while
      -- the kernel driver is unbound from the interface (else "creating comm
      -- object failed"); no RAM, no serial
      driver_dir = "/sys/bus/usb/drivers/rockusb",
      -- by rkdeveloptool rci, by the gadget's soc=
      chips = { ["38 38 35 33"] = { chip = "RK3588", type = "RK1" }, RK3588 = { chip = "RK3588", type = "RK1" } } },
    { name = "rpiboot", boot = { "0a5c:2711" }, disk = { "0a5c:0001", "0a5c:0104" }, tool = "rpiboot",
      -- usbboot mass-storage-gadget64: a disk per CM4 block device, its name
      -- in the inquiry string (vendor + product)
      named = { "0a5c:0104" },
      node_name = "mmcblk0",
      -- inventory: the gadget's configuration string carries the board
      -- revision code (type, RAM), its serial string the CM4 serial
      type = "CM4",
      loader = "/opt/rpiboot/share/rpiboot/msd", env = "BMCLI_RPIBOOT_DIR", timeout_s = 60,
      -- preferred if present; rpiboot -d <run_dir>/rpiboot-msg64, its
      -- bootfiles.bin a link to it; BMCLI_CM4_MSG64="" uses the legacy one
      gadget_bin = "/mmc/CM4/turingpi2-alpine.CM4.mass-storage-gadget64.bin",
      gadget_env = "BMCLI_CM4_MSG64" },
  },
  run_dir = "/run/bmcli", run_env = "BMCLI_RUN_DIR",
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

board.profiles = {
  -- no latch: enable lines are SoC pins PD8..PD11
  v2_4 = profile {
    name = "v2_4",
    model = "Turing Pi 2 (v2.4)",
    -- USB of the nodes (bmcd hal/pin_controller.rs UsbMuxSwitch): a mux
    -- picks one node, a switch routes it to the BMC or the USB-A port
    usb = {
      -- USB_SWITCH, PG5: 1 = node USB to the BMC (then no USB-A port power)
      route = { chip = "gpiochip0", line = 197, bmc = 1 },
      port_power = "/sys/bus/platform/devices/usb-port-power/state",
      -- USB_SEL1 PG1, USB_OE1 PG2, USB_SEL2 PG0, USB_OE2 PG3, per node
      mux = { chip = "gpiochip0", lines = { 193, 194, 192, 195 },
        nodes = { { 0, 0, 1, 1 }, { 1, 0, 1, 1 }, { 1, 1, 0, 0 }, { 1, 1, 1, 0 } } },
      -- "nodes" aggregator: node USB as device, boot from USB (RK1: maskrom)
      device_line = "node%d-usbotg-dev",
      boot_line = "node%d-rpiboot",
      -- off before the USB boot (a cold boot reads the boot pin), boot pin
      -- held after power on, then waiting for the USB device, the disk
      settle_ms = 2000, boot_hold_ms = 1000, enum_timeout_ms = 15000, disk_timeout_ms = 30000,
      poll_ms = 250,
      -- after the first disk: wait until the disk list is unchanged that long
      -- (the CM4 gadget brings one LUN per block device)
      disk_settle_ms = 1500,
    },
  },
  -- enable lines and rails go through a gpio-latch, its shadow word is kept
  -- in SoC SRAM across a warm BMC reboot (cleared by the SPL on cold boot)
  v2_5 = profile {
    name = "v2_5",
    model = "Turing Pi 2 (v2.5)",
    latch = {
      dir = "/sys/bus/platform/devices/gpio-latch",
      atx_bit = 0,
      node1_en_bit = 8, -- node n is bit 8 - (n - 1), active low
    },
  },
}

-- picks the profile from the device tree model string
-- override with BMCLI_BOARD=v2_4|v2_5
function board.detect(hal)
  local forced = os.getenv("BMCLI_BOARD")
  if forced and forced ~= "" then
    local p = board.profiles[forced]
    if not p then
      return nil, { errmsg = "unknown BMCLI_BOARD '" .. forced .. "', use v2_4 or v2_5", exitcode = 2 }
    end
    return p
  end
  local model = hal.read("/proc/device-tree/model")
  if not model then
    return nil, { errmsg = "cannot read /proc/device-tree/model, set BMCLI_BOARD", exitcode = 2 }
  end
  model = model:gsub("%z", "")
  if model:find("Turing Pi 2", 1, true) then
    if model:find("v2.4", 1, true) then
      return board.profiles.v2_4
    end
    return board.profiles.v2_5 -- v2.5, v2.5.1
  end
  return nil, { errmsg = "unsupported board '" .. model .. "', set BMCLI_BOARD", exitcode = 2 }
end

return board

-- vim: ts=2 et sw=2 ft=lua
