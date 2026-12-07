{
  lib,
  pkgs,
}: {
  name,
  binaries,
  inputs,
  env,
}: let
  script = pkgs.writeShellScript "${name}-run" ''
    set -euo pipefail
    ${lib.concatLines (lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") env)}
    export RUST_BACKTRACE=1

    work="$(mktemp -d)"
    cp -r ${binaries.src}/. "$work"
    chmod -R +w "$work"
    cd "$work"
    mkdir -p target/debug
    if [ -d ${binaries}/bin ]; then
      cp -r ${binaries}/bin/. target/debug
    fi

    for file in $(${lib.getExe pkgs.jq} -r 'keys[]' ${binaries}/tests.json); do
      cp ${binaries}/tests/"$file" target/debug/"$file"
      target/debug/"$file"
    done
  '';
in
  pkgs.testers.runNixOSTest {
    inherit name;
    nodes.machine = {
      users.users.tester = {
        isNormalUser = true;
        createHome = true;
      };
      environment.systemPackages = inputs;
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
    };
    testScript = ''
      start_all()
      machine.wait_for_unit("multi-user.target")
      print(machine.succeed("su - tester -c ${script} 2>&1", timeout=1800))
    '';
  }
