# bash completion for NAND (turingpi2-NAND.bash)
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# NAND COMMAND [ARGS]: the commands of /usr/local/bin/NAND, short forms
# understood; flash mmc takes a root image (*.sqfs) and options.

_NAND() {
  local cur="${COMP_WORDS[COMP_CWORD]}" cmd="${COMP_WORDS[1]:-}" sub="${COMP_WORDS[2]:-}"
  local IFS=$'\n'

  if [ "$COMP_CWORD" = 1 ]; then
    COMPREPLY=( $(compgen -W $'flash\nunlock\nlock\nstatus\nattach\ndetach\nsync\nkexec\nbackup\n--help' -- "$cur") )
    return
  fi

  case "$cmd" in
    flash | fl )
      if [ "$COMP_CWORD" = 2 ]; then
        COMPREPLY=( $(compgen -W 'mmc' -- "$cur") )
      elif [ "$sub" = mmc ]; then
        # what is given already: options are offered once, one image only
        local w opts=$'--yes\n--dont-write-uboot' img=
        for w in "${COMP_WORDS[@]:3:COMP_CWORD-3}"; do
          case "$w" in
            -* ) opts="$(printf '%s\n' "$opts" | grep -vx -- "$w")" ;;
            * ) img=y ;;
          esac
        done
        if [[ $cur == -* ]] || [ -n "$img" ]; then
          COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
        else
          # a root image: *.sqfs files and directories to get there
          compopt -o filenames 2> /dev/null
          COMPREPLY=( $(compgen -f -X '!*.sqfs' -- "$cur"; compgen -d -- "$cur") )
        fi
      fi
      ;;
    kexec )
      if [ "$COMP_CWORD" = 2 ]; then
        COMPREPLY=( $(compgen -W $'mmc\n--yes' -- "$cur") )
      elif [ "$sub" = mmc ] && [ "$COMP_CWORD" = 3 ]; then
        COMPREPLY=( $(compgen -W '--yes' -- "$cur") )
      fi
      ;;
  esac
}
complete -F _NAND NAND
