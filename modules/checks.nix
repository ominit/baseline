{lib, ...}: {
  perSystem = {self', ...}: {
    checks =
      lib.mapAttrs' (name: lib.nameValuePair "package-${name}") self'.packages
      // lib.mapAttrs' (name: lib.nameValuePair "devShell-${name}") self'.devShells;
  };
}
