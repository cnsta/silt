# silt

What the river leaves behind after the flood: silt opens the previous boot's
journal, says how that boot ended, and shows only what's worth reading.

- **How it ended**: powered off, rebooted, hung while shutting down, never woke
  from sleep, or ended abruptly (a crash, hard hang or power loss), with the gap
  until the next boot.
- **Notable events**: kernel oops/BUG/panic/lockups, hardware errors (MCE, I/O),
  OOM kills, coredumps and segfaults, GPU timeouts and resets, failed units, and
  errors. Repeats are collapsed (`×340`) and a short list of routine complaints
  is hidden (`-noise` or `n` shows them). Podman logs everything a container
  writes to stderr as an error. For those lines silt goes by the level the text
  states (`level=info`, `INFO`, `s6-rc: info:`, …), and counts a line that
  states no level as a warning.
- **New in this boot**: an event is marked `+` if nothing like it was logged in
  the 5 boots before (`-history <n>`, 0 turns it off), so the errors every boot
  has don't bury the one that matters. `+` in the TUI or `-plain -new` lists
  only those.
- **Last 60s**: everything logged right before the end (at most 10 000 lines).
- **pstore**: panics that never reached the journal, if readable.

```text
silt              # the previous boot, in a TUI
silt -b -3        # boot offsets are journalctl's
silt -list        # every boot and whether it ended cleanly
silt -plain       # text, for pipes and ssh (the default when stdout isn't a tty)
silt -plain -new  # only what the boots before didn't have
silt -h           # every option
```

Completions for bash, fish and zsh are in `contrib/completion/`, and the Nix
package installs them. `-b` completes the boot offsets, in fish and zsh with
their date and ending.

Keys: `tab` or `1` to `4` views, `j`/`k` move, `enter` details with the lines of
the entry's unit around it (`u` switches to the whole boot and back, `g`/`G`
jump to the boot's start/end), `/` search, `+` new only, `b` pick a
boot, `n` toggle noise, `q` quit, `?` every key.

Copying: `y` copies the selected lines, or the one under the cursor, to the
clipboard as `date time ident (unit): message`, with the whole message. `x`
selects the line and extends downward (Shift+↑/↓ extend both ways), `space`
toggles single lines, `esc` clears. The copy goes through the terminal (OSC 52),
so it works over ssh. tmux needs `set-clipboard on`.

Reading the system journal needs root or the `systemd-journal` or `wheel` group.

Big journals stay fast: silt reads only the warnings, kernel lines and catalog
events it classifies (through the journal's index) plus the last 60 s, keeps one
copy of each repeated event with an exact count, and reads the lines around an
entry only when you open it. What earlier boots logged (for the `+` marks) is
kept in `$XDG_CACHE_HOME/silt` (`~/.cache/silt`, usually KBs per boot), so a
flood in an old boot is read once, not on every start. `-no-cache` turns this
off.

NixOS: add the flake as an input, import `silt.nixosModules.default`, and set
the options below. The module builds silt with your system's nixpkgs, which
needs `zig_0_17`.

```nix
programs.silt = {
  enable = true;
  # users = ["alice"];  # adds them to systemd-journal, not needed for wheel
};
```

Build: `nix develop path:. -c zig build`, or `nix build path:.`. A bare
`zig build` needs Zig 0.17, pkg-config and libsystemd's development files, which
NixOS only has inside the dev shell.
