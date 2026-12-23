{
  lib,
  root,
  formatters,
}: let
  # The formatters baseline sets up. Any other one may read files that none of the patterns match.
  known = ["alejandra" "baseline-lock" "deadnix" "jsonfmt" "just" "rustfmt" "taplo" "yamlfmt"];
  patterns = lib.unique (map (pattern: lib.last (lib.splitString "/" pattern)) (lib.concatMap (formatter: formatter.includes) (builtins.attrValues formatters)));
  # Matches at least what treefmt does: names only, and every name if the pattern has more than a "*".
  matches =
    map (pattern:
      if builtins.match "[A-Za-z0-9._*-]+" pattern == null
      then ".*"
      else lib.replaceStrings ["\\*"] [".*"] (lib.escapeRegex pattern))
    patterns;
  read = file: file.hasExt "toml" || lib.hasPrefix "." file.name || lib.any (regex: builtins.match regex file.name != null) matches;
in
  lib.fileset.toSource {
    inherit root;
    fileset =
      if lib.all (name: builtins.elem name known) (builtins.attrNames formatters)
      then lib.fileset.fileFilter read root
      else root;
  }
