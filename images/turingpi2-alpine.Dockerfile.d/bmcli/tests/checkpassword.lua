-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- a checkpassword program for the tests (the DJB interface, as
-- bmcli-checkpassword-pam): reads "user\0password\0timestamp\0" from fd 3;
-- admin / s3cret: ok (runs the arguments, if any, else exit 0); user
-- "broken": exit 111 (temporary); else exit 1
-- -a FILE: the account only (as the helper's -a): admin ok while FILE
-- does not exist, "broken" (or FILE with "broken" in it) 111, else 1
local f = io.open("/dev/fd/3", "rb")
local data = f and f:read("a") or ""
local user, pass = data:match("^([^%z]*)%z([^%z]*)%z")
if user == "broken" then os.exit(111) end
if arg[1] == "-a" then
  local d = io.open(arg[2] or "", "r")
  if not d then os.exit(user == "admin" and 0 or 1) end
  local why = d:read("a")
  d:close()
  os.exit(why:find("broken") and 111 or 1)
end
if user ~= "admin" or pass ~= "s3cret" then os.exit(1) end
if arg[1] then os.exit(os.execute(table.concat(arg, " ")) and 0 or 1) end
os.exit(0)
