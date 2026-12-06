{lib, ...}: {
  perSystem = {config, ...}: {
    checks =
      lib.concatMapAttrs (name: package: {"package-${name}" = package;}) config.packages
      // lib.concatMapAttrs (name: shell: {"devShell-${name}" = shell;}) config.devShells;
  };
}
