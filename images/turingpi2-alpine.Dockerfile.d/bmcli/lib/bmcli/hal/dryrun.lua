-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Wraps a HAL: reads go through, every change is printed instead of done.

return function(inner, out)
  out = out or function(s) io.stdout:write(s, "\n") end
  local hal = {}
  for k, v in pairs(inner) do hal[k] = v end
  hal.name = inner.name .. "+dryrun"
  function hal.write(path, value)
    out("would: echo " .. tostring(value) .. " > " .. path)
    return true
  end
  function hal.write_atomic(path, content)
    out("would: write " .. path .. " (" .. #content .. " bytes)")
    return true
  end
  function hal.gpio_set(line, value)
    out("would: gpioset -t0 " .. line .. "=" .. tostring(value))
    return true
  end
  function hal.mkdir_p(dir)
    out("would: mkdir -p " .. dir)
    return true
  end
  function hal.sleep_ms(ms)
    if ms and ms > 0 then out("would: sleep " .. ms .. "ms") end
  end
  return hal
end

-- vim: ts=2 et sw=2 ft=lua
