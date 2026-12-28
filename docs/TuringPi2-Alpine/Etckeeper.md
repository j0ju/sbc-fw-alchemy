# TuringPi2 - Alpine: etckeeper

`etckeeper` keeps `/etc` in git: `apk` commits the changes before and
after each package install or removal, and you can commit your own
changes. It is **not in the standard image** (it pulls in git, a lot for a
BMC with a small root partition); add it when you want it.

## In the image

Add the recipe to `images/turingpi2-alpine.Dockerfile.d/Dockerfile.seed`
and rebuild:

```
RECIPE alpine/etckeeper
```

`recipes/alpine/etckeeper/095_etckeeper.sh` creates the repository in
`/etc` (branch `main`, user `root`, a `.gitignore` for backup files and
`resolv.conf`, aliases `co`, `br`, `ci`, `st`, `l`) and installs
`etckeeper` and its bash completion. The image's own snippets
(`273_seed_config.sh`, `350_bmcli_add_files.sh`) commit at their end when
etckeeper is there, so the history starts with the image's config.
etckeeper's cache `/var/cache/etckeeper` is a link to `/tmp/cache/etckeeper`
(RAM).

## On a running system

```
MMC rw                   # if RO=yes
apk add etckeeper etckeeper-bash-completion
etckeeper init
etckeeper commit -m "initial commit"
MMC ro
```

The repository (`/etc/.git`) lives in the overlay like every other change
to `/etc`, so it survives `OS update` and is part of `OS snapshot`.
`Ovl` leaves the etckeeper files out unless given `--etckeeper`.

Usage: `cd /etc; git log`, `git diff`, `etckeeper commit -m "..."`.
