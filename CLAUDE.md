# sbc-img-alchemy: notes for Claude

## Snippet numbering

Snippets included and run while the Dockerfile is created (recipes and
`images/*.Dockerfile.d/`) run in name order. The number says what they do:

| prefix | purpose |
|---|---|
| `0??_*.sh*` | prepare the image |
| `1??_*.sh*` | add and remove packages |
| `2??_*.sh*` | configuration and patches, OS level |
| `[3-8]??_*.sh*` | configuration and patches, platform level |
| `9??_*.sh*` | the same, not yet decided where to place |

A recipe doing both, packages and files, is split (eg. `150_bmcli_install_pkgs.sh`
and `350_bmcli_add_files.sh`). Platform files go after the OS level ones, so
they can override them (bmcli's conf.d hooks after `SBC+kexec/230_*`).

## Init files in Alpine images

Images with the recipe `alpine/SBC+openrc-init+overlay` have
`/usr/local/sbin/update-rc`, which links `/usr/local/sbin/rc<service>` to each
`/etc/init.d` file. A snippet (recipe or image) that adds init files must run
it at its end, guarded for images without that recipe:

```sh
! [ -x /target/usr/local/sbin/update-rc ] || \
  chroot /target /usr/local/sbin/update-rc 1> /dev/null
```

An earlier run (eg. the image's `273_seed_config.sh`) does not cover files
added by later snippets.

## Topic notes

- Turing Pi 2 BMC, bmcli and the kexec reboot: `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`
  (hardware findings, workarounds, open ideas). Read it before working on
  `images/turingpi2-alpine.Dockerfile.d/bmcli/` or the Turing Pi 2 kernel.
