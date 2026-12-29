{
  pkgs,
  vm,
}: let
  inherit (pkgs) lib;
  vmTools = pkgs.vmTools.override {kernel = pkgs.linux_latest;};
in
  {
    name,
    binaries,
    runTests,
    inputs,
    env,
  }: let
    testEnv =
      {
        HOME = "/home/tester";
        USER = "tester";
        LOGNAME = "tester";
        PATH = lib.makeBinPath (inputs ++ pkgs.stdenvNoCC.initialPath);
      }
      // env;
    runner = pkgs.writeShellScript "${name}-guest" ''
      set -euo pipefail
      export PATH=${pkgs.coreutils}/bin
      echo 'tester:x:1001:1001::/home/tester:/bin/sh' >> /etc/passwd
      echo 'tester:x:1001:' >> /etc/group
      install -d -o 1001 -g 1001 /home/tester
      cd /home/tester
      exec timeout --kill-after=10s 30m ${lib.getExe' pkgs.util-linux "setpriv"} --reuid=1001 --regid=1001 --clear-groups \
        env -i ${lib.escapeShellArgs (lib.mapAttrsToList (key: value: "${key}=${value}") testEnv)} \
        ${runTests} ${binaries}
    '';
  in {
    inherit runner;
    check = vmTools.runInLinuxVM (pkgs.runCommand name {
        inherit (vm) memSize;
        QEMU_OPTS = "-smp ${toString vm.cores} -nic none";
      } ''
        ${runner}
        touch "$out"
      '');
  }
