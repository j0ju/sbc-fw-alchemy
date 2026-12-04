-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Turing Pi 2 v2.4: everything that is v2.4 only, as data.
local c = require("bmcli.board.common")

-- no latch: enable lines are SoC pins PD8..PD11
return c.profile {
  name = "v2_4",
  model = "Turing Pi 2 (v2.4)",
  -- USB of the nodes (bmcd hal/pin_controller.rs UsbMuxSwitch): a mux
  -- picks one node, a switch routes it to the BMC or the USB-A port
  usb = c.usb {
    -- USB_SWITCH, PG5: 1 = node USB to the BMC (then no USB-A port power)
    route = { chip = "gpiochip0", line = 197, bmc = 1, alt = "usb-a" },
    port_power = "/sys/bus/platform/devices/usb-port-power/state",
    -- USB_SEL1 PG1, USB_OE1 PG2, USB_SEL2 PG0, USB_OE2 PG3, per node
    mux = { chip = "gpiochip0", lines = { 193, 194, 192, 195 },
      nodes = { { 0, 0, 1, 1 }, { 1, 0, 1, 1 }, { 1, 1, 0, 0 }, { 1, 1, 1, 0 } },
      -- no node: both switches off (OE1, OE2 high, active low); bmcd never
      -- does this, "bmcli node usb release"
      release = { [2] = 1, [4] = 1 } },
    -- "nodes" aggregator: node USB as device
    device_line = "node%d-usbotg-dev",
    -- nodes in msd at the same time: the mux routes one node to the BMC
    msd_max = 1,
  },
}

-- vim: ts=2 et sw=2 ft=lua
