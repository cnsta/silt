# Bash completion for silt.

_silt() {
  local cur prev options
  COMPREPLY=()
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD - 1]}"

  case $prev in
  -b)
    # journalctl's boot offsets, newest first.
    mapfile -t COMPREPLY < <(compgen -W "$(silt -list 2>/dev/null | awk '{ print $1 }' | tac)" -- "$cur")
    return 0
    ;;
  -history)
    mapfile -t COMPREPLY < <(compgen -W "0 5" -- "$cur")
    return 0
    ;;
  esac

  options="-h -help --help -version --version -b -list -plain -noise -history -no-cache"
  # -new only means something with -plain.
  local word
  for word in "${COMP_WORDS[@]:1:COMP_CWORD-1}"; do
    [[ $word == -plain ]] && options+=" -new"
  done

  mapfile -t COMPREPLY < <(compgen -W "$options" -- "$cur")
  return 0
} && complete -F _silt silt
