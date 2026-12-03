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

## Topic notes

- Turing Pi 2 BMC, bmcli and the kexec reboot: `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`
  (hardware findings, workarounds, open ideas). Read it before working on
  `images/turingpi2-alpine.Dockerfile.d/bmcli/` or the Turing Pi 2 kernel.
