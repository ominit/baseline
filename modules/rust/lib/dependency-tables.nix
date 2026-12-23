cargo:
builtins.concatMap (table: [
  (table.dependencies or {})
  (table.dev-dependencies or {})
  (table.build-dependencies or {})
])
([cargo] ++ builtins.attrValues (cargo.target or {}))
