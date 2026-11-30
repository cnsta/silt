{
  lib,
  stdenv,
  zig,
  systemdLibs,
  pkg-config,
  installShellFiles,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "silt";
  # build.zig.zon's version: bump it there.
  version = lib.pipe ../../../build.zig.zon [
    builtins.readFile
    (builtins.split ''\.version = "([^"]+)"'')
    (builtins.filter builtins.isList)
    builtins.head
    builtins.head
  ];

  src = lib.fileset.toSource {
    root = ../../..;
    fileset = lib.fileset.unions [
      ../../../build.zig
      ../../../build.zig.zon
      ../../../src
      ../../../contrib
    ];
  };

  nativeBuildInputs = [
    zig
    pkg-config
    installShellFiles
  ];

  buildInputs = [systemdLibs];

  zigBuildFlags = ["-Doptimize=ReleaseSafe"];

  doCheck = true;

  zigCheckFlags = finalAttrs.zigBuildFlags;

  postInstall = ''
    installShellCompletion --cmd silt \
      --bash contrib/completion/silt.bash \
      --fish contrib/completion/silt.fish \
      --zsh contrib/completion/silt.zsh
  '';

  meta = {
    description = "Shows what the previous boot left behind: how it ended and its notable journal events";
    license = lib.licenses.bsd0;
    mainProgram = "silt";
    platforms = lib.platforms.linux;
  };
})
