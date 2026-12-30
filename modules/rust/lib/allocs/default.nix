{pkgs}:
pkgs.runCommandCC "baseline-allocs" {
  buildInputs = [pkgs.elfutils];
} ''
  mkdir "$out"
  cd ${./.}
  $CC -O2 -Wall -Werror -fno-optimize-sibling-calls -fPIC -shared record.c -o "$out/record.so"
  $CC -O2 -Wall -Werror run.c report.c -ldw -o "$out/run"
''
