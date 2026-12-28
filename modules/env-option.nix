{lib}: {
  path,
  description,
  reserved ? [],
}:
lib.mkOption {
  inherit description;
  type = lib.types.attrsOf lib.types.str;
  default = {};
  apply = env: let
    invalid = lib.findFirst (name: name == "" || lib.hasInfix "=" name) null (builtins.attrNames env);
    managed = lib.findFirst (name: env ? ${name}) null reserved;
  in
    if invalid != null
    then throw "baseline: ${path} has an invalid environment variable name ${builtins.toJSON invalid}. Names cannot be empty or contain '='."
    else if managed != null
    then throw "baseline: ${path}.${managed} is set by the test runner and cannot be overridden."
    else env;
}
