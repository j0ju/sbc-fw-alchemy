-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Controls the simulated board of hal/mock.lua (BMCLI_MOCK_FILE)
--   mockctl.lua reset v2_4|v2_5
--   mockctl.lua reboot warm|kexec|cold
--   mockctl.lua log        - changes done since the last clear, one per line
--   mockctl.lua clear      - clear the change log
--   mockctl.lua set PATH VALUE | line NAME VALUE  - poke the simulated hardware
--   mockctl.lua file PATH CONTENT                - any file ("" removes it)
--   mockctl.lua get PATH   - read a file of the simulated hardware
--   mockctl.lua undriven NAME VALUE  - line reads VALUE but is an input
--   mockctl.lua sata N 0|1 - a SATA disk on node N (CM4 gadget: 2nd LUN)
--   mockctl.lua module N rk1|cm4|cm5|none - what is in slot N
--   mockctl.lua emmc N 0|1 - the eMMC of the module in slot N (default 1)
--   mockctl.lua tty DEV SPEED [raw]|none - a tty (stty), none removes it
--   mockctl.lua mdev 0|1   - the mdev hook's /dev/nodeN/<name> links of
--                            the disks added from now on (default 0)

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = (os.getenv("BMCLI_LIB") or (dir .. "/../lib")) .. "/?.lua;" .. package.path
local mock = require("bmcli.hal.mock")

local cmd = arg[1]
if cmd == "reset" then
  mock.ctl_reset(arg[2] or "v2_5")
elseif cmd == "reboot" then
  mock.ctl_reboot(arg[2] or "warm")
elseif cmd == "log" then
  for _, l in ipairs(mock.ctl_log()) do print(l) end
elseif cmd == "clear" then
  mock.ctl_clear_log()
elseif cmd == "set" then
  assert(mock.write(arg[2], arg[3]))
  mock.ctl_clear_log()
elseif cmd == "file" then
  mock.ctl_file(arg[2], arg[3] or "")
elseif cmd == "get" then
  io.write(mock.read(arg[2]) or "")
elseif cmd == "line" then
  assert(mock.gpio_set(arg[2], tonumber(arg[3])))
  mock.ctl_clear_log()
elseif cmd == "undriven" then
  mock.ctl_undriven(arg[2], tonumber(arg[3]))
elseif cmd == "sata" then
  mock.ctl_sata(tonumber(arg[2]), arg[3] == "1")
elseif cmd == "module" then
  mock.ctl_module(tonumber(arg[2]), arg[3])
elseif cmd == "emmc" then
  mock.ctl_emmc(tonumber(arg[2]), arg[3] == "1")
elseif cmd == "tty" then
  mock.ctl_tty(arg[2], arg[3] ~= "none" and { speed = tonumber(arg[3]), raw = arg[4] == "raw" } or nil)
elseif cmd == "mdev" then
  mock.ctl_mdev(arg[2] == "1")
else
  io.stderr:write("usage: mockctl.lua reset|reboot|log|clear|set|get|line|undriven|sata|module|emmc|tty|mdev ...\n")
  os.exit(1)
end

-- vim: ts=2 et sw=2 ft=lua
