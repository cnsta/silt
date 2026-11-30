# Fish completion for silt.

complete -c silt -f

function __silt_boots
    silt -list 2>/dev/null | string replace -r '^\s*(-?\d+)\s+\S+\s+(.*?)\s*$' '$1\t$2' | string replace -ra '\s{2,}' '  ' | tac
end

set -l opt -n "not __fish_prev_arg_in -b -history"
complete -c silt -n "__fish_prev_arg_in -b" -k -a "(__silt_boots)"
complete -c silt -n "__fish_prev_arg_in -history" -a "0\toff 5\tdefault"

complete -c silt $opt -s h -o help -l help -d "Print usage"
complete -c silt $opt -o version -l version -d "Print the version"
complete -c silt $opt -o b -d "Open boot n (default -1)"
complete -c silt $opt -o list -d "List the boots and how each ended"
complete -c silt $opt -o plain -d "Print a summary instead of the viewer"
complete -c silt $opt -o noise -d "Keep the warnings hidden as noise"
complete -c silt $opt -o history -d "Boots to compare with for new (+)"
complete -c silt $opt -o new -n "__fish_seen_argument -o plain" -d "Only the new notable events"
complete -c silt $opt -o no-cache -d "Don't use ~/.cache/silt"
