-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Turing Pi 2 v2.5, v2.5.1: everything that is v2.5 only, as data.
local c = require("bmcli.board.common")

-- enable lines and rails go through a gpio-latch, its shadow word is kept
-- in SoC SRAM across a warm BMC reboot (cleared by the SPL on cold boot)
return c.profile {
  name = "v2_5",
  model = "Turing Pi 2 (v2.5)",
  latch = {
    dir = "/sys/bus/platform/devices/gpio-latch",
    atx_bit = 0,
    node1_en_bit = 8, -- node n is bit 8 - (n - 1), active low
    -- the rail of node n: the latch line its regulator holds (gpioinfo
    -- consumer), v2.5 slot1..4 on bits 4, 2, 3, 1, v2.5.1 4, 3, 2, 1
    rail_consumer = "regulator-slot%d",
  },
  -- USB of the nodes (bmcd hal/pin_controller.rs UsbHub, v2.5 DTS):
  -- every node is a USB device on a hub port, the hub goes to the BMC or
  -- the USB-C port (4XNODE USB_OTG); tested 12/2026 on a v2.5.1 board
  -- (hub 1-1 on ehci1's bus 1, two nodes in msd at once)
  usb = c.usb {
    -- USB_SWITCH_V2_5, PG2: 1 = the hub to the BMC
    route = { chip = "gpiochip0", line = 194, bmc = 1, alt = "usb-c" },
    -- GL850G (DTS: ehci1 hub@1 "usb5e3,608"), node n on its port n:
    -- the node's USB device is <hub>.<n> (eg. 2-1.3), several at once
    hub = { id = "05e3:0608" },
    -- node 1 only: its USB to the hub (0, 0) or to its USB-A port (1, 1),
    -- NODE1_OUTPUT_SWITCH_V2_5 PG0, NODE1_SOURCE_SWITCH_V2_5 PG1
    node1_source = { chip = "gpiochip0", lines = { 192, 193 }, hub = { 0, 0 }, node = 1 },
    -- no device_line: only node1-usbotg-dev exists, bmcd leaves it alone
    -- nodes in msd at the same time: all, each on its hub port
    msd_max = 4,
  },
}

-- vim: ts=2 et sw=2 ft=lua
