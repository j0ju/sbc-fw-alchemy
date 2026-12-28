# TuringPi2 - Alpine: U-Boot by hand

U-Boot of the BMC (`/dev/mtd0`), its environment in the UBI volume
`uboot-env` of the NAND (`fw_printenv`, `fw_setenv`, `/etc/fw_env.config`;
on the SD/MMC system `NAND attach` first). See also [NAND.md](NAND.md).

## Boot the NAND system from the U-Boot prompt

```
devnum=0
devtype=ubi
ubi part spi-nand0
run distro_bootcmd
```

## Boot the SD/MMC card once: `nextboot`

Boot the SD/MMC card once on the next reset, from the U-Boot in `/dev/mtd0`
(a card without U-Boot, `flash mmc --dont-write-uboot`): U-Boot runs `nextboot` once, deletes it and
saves its environment (UBI volume `uboot-env`, `/etc/fw_env.config`; on the
SD/MMC system `NAND attach` first). If the card does not boot, it goes on
with NAND.

`nextboot` must be a single command: U-Boot sets it again with
`env set _nextboot ${saved_nextboot}`, which splits a value at `;` (seen:
`"_nextboot" not defined`, then NAND). So the commands go into a helper
variable `bootcmd_sd`, set once (it stays), and `nextboot` runs it:

```
printf '%s\n' \
  "bootcmd_sd setenv devtype mmc; setenv devnum 0; run bootcmd_partitions; setenv devtype ubi; setenv devnum 0" \
  "nextboot run bootcmd_sd" > /tmp/env.script
fw_setenv -s /tmp/env.script    # later: fw_setenv nextboot 'run bootcmd_sd'
touch /run/nokexec; reboot
```

A fixed boot order (SD first, NAND as fallback) works the same way in
`boot_targets_ubi_normalboot` (eg. `nextboot sd ubi_primary ubi_secondary`
with that command as `bootcmd_sd`); A/B or other boot schemes are an idea.
