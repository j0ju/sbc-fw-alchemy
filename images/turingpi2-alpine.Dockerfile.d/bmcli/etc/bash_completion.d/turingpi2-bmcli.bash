# bash completion for bmcli and its multicall name Node (turingpi2-bmcli.bash)
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# The candidates come from bmcli itself ("bmcli __complete WORDS...", one per
# line, no hardware access), so completion follows its command tables;
# abbreviations typed before (eg. "n p") are understood as bmcli does.

_bmcli() {
  local cur="${COMP_WORDS[COMP_CWORD]}" IFS=$'\n'
  if [[ $cur == -* ]]; then
    COMPREPLY=( $(compgen -W $'-n\n--dry-run\n-v\n--verbose\n-t\n--timing\n-L\n--local\n-k\n--keep-msd\n-y\n--yaml\n-h\n--help' -- "$cur") )
    return
  fi
  COMPREPLY=( $(compgen -W "$("${COMP_WORDS[0]}" __complete "${COMP_WORDS[@]:1:COMP_CWORD-1}" 2> /dev/null)" -- "$cur") )
}
complete -F _bmcli bmcli Node
