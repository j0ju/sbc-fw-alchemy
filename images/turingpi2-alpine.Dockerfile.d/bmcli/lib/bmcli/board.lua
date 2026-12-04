-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Board profiles: everything that differs between Turing Pi 2 revisions is
-- data in board/<revision>.lua (shared parts in board/common.lua), the
-- logic in ops.lua does not branch on the revision, only on that data.
-- Which one: BMCLI_BOARD, else "board" in the config file (config.lua),
-- else detected from the device tree model.

local board = {}

board.profiles = {
  v2_4 = require("bmcli.board.v2_4"),
  v2_5 = require("bmcli.board.v2_5"),
}

-- the profile: forced (BMCLI_BOARD or "board" of the config file, its
-- source named in errors), else from the device tree model string
function board.detect(hal, forced, source)
  if forced == nil then forced, source = os.getenv("BMCLI_BOARD"), "BMCLI_BOARD" end
  if forced and forced ~= "" then
    local p = board.profiles[forced]
    if not p then
      return nil, { errmsg = string.format("unknown board '%s' (%s), use v2_4 or v2_5", forced,
        source or "BMCLI_BOARD"), exitcode = 2 }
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
