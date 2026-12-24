# The project that tests/nix.py submits. nix/local-test.nix builds the same
# outputs beforehand, so its offline guest has nothing left to build.
pkgs: rec {
  demo = pkgs.writeShellScriptBin "compute-greeting" ''
    echo "$1" > result
  '';
  shell = pkgs.mkShell {
    packages = [ demo ];
    shellHook = "export WORD=ready";
  };
}
