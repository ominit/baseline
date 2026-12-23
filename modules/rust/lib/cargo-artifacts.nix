{
  lib,
  cargoSources,
  members,
}: {
  removeMembers = targetDir:
    lib.concatMapStrings (path: let
      name = lib.escapeShellArg (cargoSources.packageName path);
      libName = lib.escapeShellArg (cargoSources.libName path);
    in ''
      rm -rf ${targetDir}/*/build/${name} ${targetDir}/*/build/${name}-* \
        ${targetDir}/*/.fingerprint/${name}-* ${targetDir}/*/deps/${libName}-* \
        ${targetDir}/*/deps/lib${libName}-* ${targetDir}/*/deps/lib${libName}.* \
        ${targetDir}/doc/${libName}
    '')
    members
    + ''
      rm -rf ${targetDir}/*/incremental ${targetDir}/*/examples
      find ${targetDir}/* -mindepth 1 -maxdepth 1 -type f ! -name '.*' -delete
    '';

  # Cargo rebuilds a crate when a dependency's output is newer than its own. The store resets every
  # mtime and a plain copy stamps files in copy order, so every file gets the same time instead.
  restore = artifacts: targetDir: ''
    cp -r ${artifacts} ${targetDir}
    chmod -R u+w ${targetDir}
    restoredAt="$(date +%s)"
    find ${targetDir} -exec touch -h -d "@$restoredAt" {} +
  '';
}
