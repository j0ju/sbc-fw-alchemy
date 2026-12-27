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
  function hal.gpio_set_lines(chip, list)
    local d = {}
    for _, lv in ipairs(list) do d[#d + 1] = lv[1] .. "=" .. tostring(lv[2]) end
    out("would: gpioset -t0 " .. (chip and ("-c " .. chip .. " ") or "") .. table.concat(d, " "))
    return true
  end
  function hal.tty_set(dev, baud)
    out("would: stty -F " .. dev .. " " .. tostring(baud) .. " raw -echo")
    return true
  end
  function hal.exec(argv)
    out("would: " .. table.concat(argv, " "))
    return 0, ""
  end
  function hal.net(argv)
    out("would: " .. table.concat(argv, " "))
    return 0, ""
  end
  function hal.spawn_detached(argv, delay_s)
    out("would: after " .. tostring(delay_s) .. "s: " .. table.concat(argv, " "))
    return 0
  end
  function hal.kill_timer(pid)
    out("would: kill timer " .. tostring(pid))
    return true
  end
  function hal.pipe(cmds)
    local parts = {}
    for i, argv in ipairs(cmds) do parts[i] = table.concat(argv, " ") end
    out("would: " .. table.concat(parts, " | "))
    return 0, ""
  end
  function hal.spawn(cmds, opts)
    local parts = {}
    for i, argv in ipairs(cmds) do parts[i] = table.concat(argv, " ") end
    if opts and opts.input then parts[1] = parts[1] .. " < " .. opts.input end
    out("would: " .. table.concat(parts, " | "))
    return {}
  end
  function hal.spawn_status()
    return { done = true, rc = 0, out = "", pos = 0 }
  end
  function hal.symlink(target, link)
    out("would: ln -s " .. target .. " " .. link)
    return true
  end
  function hal.remove(path)
    out("would: rm " .. path)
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
