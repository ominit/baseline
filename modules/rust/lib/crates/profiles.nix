{lib}: manifest: configProfiles: let
  manifestProfiles = manifest.profile or {};
  # Like cargo, the profiles of .cargo/config.toml are merged in before inheritance, so that the
  # profiles inheriting from one they change see the change too.
  declared = manifestProfiles // lib.mapAttrs (name: merge (manifestProfiles.${name} or {})) configProfiles;
  roots = ["dev" "release"];
  builtinParent = {
    test = "dev";
    bench = "release";
  };

  merge = settings: overlay:
    settings
    // lib.mapAttrs (key: value:
      if key == "package" && builtins.isAttrs (settings.package or null)
      then
        settings.package
        // lib.mapAttrs (spec: value:
          if builtins.isAttrs (settings.package.${spec} or null) && builtins.isAttrs value
          then settings.package.${spec} // value
          else value)
        value
      else if key == "build-override" && builtins.isAttrs (settings.build-override or null)
      then settings.build-override // value
      else value)
    overlay;

  resolve = visiting: name: let
    own = declared.${name} or {};
    parent = own.inherits or builtinParent.${name} or (throw "baseline: profile ${name} has no inherits");
    resolved =
      if builtins.elem name visiting
      then throw "baseline: profile inheritance loop through ${name}"
      else if builtins.elem name roots
      then {
        settings = {};
        root = name;
      }
      else if !(builtins.elem parent roots || builtinParent ? ${parent} || declared ? ${parent})
      then throw "baseline: profile ${name} inherits from ${parent}, which isn't defined"
      else resolve (visiting ++ [name]) parent;
    settings = removeAttrs (merge resolved.settings own) ["inherits"];
  in {
    inherit (resolved) root;
    settings =
      if builtins.elem name roots
      then settings
      else settings // {inherits = resolved.root;};
  };
in
  lib.genAttrs (lib.unique (roots ++ ["test" "bench"] ++ builtins.attrNames declared)) (name: (resolve [] name).settings)
