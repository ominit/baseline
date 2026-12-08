{lib}: let
  # buildRustCrate derives these from `release` alone. Cargo derives them from the profile of the
  # crate's library, and buildRustCrate has no hook between the exports and the build script.
  exports = release: ''
    export DEBUG="${lib.optionalString (!release) "1"}"
    export OPT_LEVEL="${
      if release
      then "3"
      else "0"
    }"
  '';

  lastCodegenOption = name: default:
    lib.foldl' (value: opt: let
      found = builtins.match "(.* )?-C ?${name}=([^ ]+).*" opt;
    in
      if found == null
      then value
      else builtins.elemAt found 1)
    default;

  profileEnv = old: let
    phase = old.configurePhase;
    release =
      if lib.hasInfix (exports true) phase
      then true
      else if lib.hasInfix (exports false) phase
      then false
      else throw "baseline: the configure phase of ${old.name} doesn't export OPT_LEVEL and DEBUG the way baseline expects";
    opts =
      if old.procMacro or false && old ? extraRustcOptsForProcMacro
      then old.extraRustcOptsForProcMacro
      else old.extraRustcOpts or [];
    optLevel =
      lastCodegenOption "opt-level" (
        if release
        then "3"
        else "0"
      )
      opts;
    debuginfo =
      lastCodegenOption "debuginfo" (
        if release
        then "0"
        else "2"
      )
      opts;
  in {
    configurePhase =
      builtins.replaceStrings [(exports release)] [
        ''
          export DEBUG=${lib.boolToString (!builtins.elem debuginfo ["0" "none"])}
          export OPT_LEVEL=${lib.escapeShellArg optLevel}
        ''
      ]
      phase;
  };

  wrap = buildRustCrate: {
    __functor = _: crate: (buildRustCrate crate).overrideAttrs profileEnv;
    override = args: wrap (buildRustCrate.override args);
  };
in
  wrap
