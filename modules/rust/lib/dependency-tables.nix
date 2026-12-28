let
  tables = kinds: cargo:
    builtins.concatMap (table: map (kind: table.${kind} or {}) kinds) ([cargo] ++ builtins.attrValues (cargo.target or {}));
in {
  all = tables ["dependencies" "dev-dependencies" "build-dependencies"];
  build = tables ["dependencies" "build-dependencies"];
  script = tables ["build-dependencies" "build_dependencies"];
  dev = tables ["dev-dependencies"];
}
