# Zsh completion for silt.

_silt_boots() {
  local -a boots
  local line
  for line in ${(@Oa)${(f)"$(silt -list 2>/dev/null)"}}; do
    local -a f
    f=(${=line})
    boots+=("${f[1]}:${f[3,5]}  ${f[6,-2]}  ${f[-1]}")
  done
  _describe -V -t boots 'boot' boots
}

_silt() {
  _arguments -s \
    '(- *)'{-h,-help,--help}'[Print usage]' \
    '(- *)'{-version,--version}'[Print the version]' \
    '-b[Open boot n (default -1)]:boot:_silt_boots' \
    '-list[List the boots and how each ended]' \
    '-plain[Print a summary instead of the viewer]' \
    '-noise[Keep the warnings hidden as noise]' \
    '-history[Boots to compare with for new (+)]:boots:((0\:off 5\:default))' \
    '-new[Only the new notable events (with -plain)]' \
    '-no-cache[Don'"'"'t use ~/.cache/silt]'
}

_silt "$@"

