{
  lib,
  crateOverrides,
  lockFile,
}: let
  overrides = lib.concatMap (package:
    lib.optional (crateOverrides ? ${package.name}) (crateOverrides.${package.name} {
      crateName = package.name;
      inherit (package) version;
    }))
  (lib.importTOML lockFile).package;
  isEnvName = name: builtins.match "[A-Z][A-Z0-9_]*" name != null;
in {
  nativeBuildInputs = lib.unique (lib.concatMap (attrs: attrs.nativeBuildInputs or []) overrides);
  buildInputs = lib.unique (lib.concatMap (attrs: attrs.buildInputs or []) overrides);
  env = lib.foldl' (env: attrs: env // lib.filterAttrs (name: _: isEnvName name) attrs // (attrs.env or {})) {} overrides;
}
