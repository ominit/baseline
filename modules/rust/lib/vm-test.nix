{
  pkgs,
  runTests,
}: {
  name,
  binaries,
  inputs,
  env,
}: let
  inherit (pkgs) lib;
  vmTools = pkgs.vmTools.override {kernel = pkgs.linux_latest;};
  testEnv =
    {
      HOME = "/home/tester";
      USER = "tester";
      LOGNAME = "tester";
      PATH = lib.makeBinPath (inputs ++ pkgs.stdenvNoCC.initialPath);
    }
    // env;
in
  vmTools.runInLinuxVM (pkgs.runCommand name {
      memSize = 2048;
      QEMU_OPTS = "-smp 2 -nic none";
    } ''
      echo 'tester:x:1000:1000::/home/tester:/bin/sh' >> /etc/passwd
      echo 'tester:x:1000:' >> /etc/group
      install -d -o 1000 -g 1000 /home/tester
      cd /home/tester
      timeout --kill-after=10s 30m ${lib.getExe' pkgs.util-linux "setpriv"} --reuid=1000 --regid=1000 --clear-groups \
        env -i ${lib.escapeShellArgs (lib.mapAttrsToList (key: value: "${key}=${value}") testEnv)} \
        ${runTests} ${binaries}
      touch "$out"
    '')
