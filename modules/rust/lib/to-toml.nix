{lib}: let
  inline = value:
    if lib.isAttrs value
    then "{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: field: "${builtins.toJSON name} = ${inline field}") value)}}"
    else if lib.isList value
    then "[${lib.concatMapStringsSep ", " inline value}]"
    else builtins.toJSON value;
in
  table: lib.concatLines (lib.mapAttrsToList (name: value: "${builtins.toJSON name} = ${inline value}") table)
