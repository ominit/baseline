{
  pkgs,
  runTests,
}: {
  name,
  binaries,
  inputs,
  env,
}: let
  script = pkgs.writeShellScript "${name}-run" ''
    ${pkgs.lib.concatLines (pkgs.lib.mapAttrsToList (name: value: "export ${name}=${pkgs.lib.escapeShellArg value}") env)}
    exec ${runTests} ${binaries}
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
