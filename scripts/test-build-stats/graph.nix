{revision}: let
  drv = name: script: attrs:
    derivation ({
        inherit name;
        system = builtins.currentSystem;
        builder = "/bin/sh";
        args = ["-c" script];
      }
      // attrs);
  library = vendored: kind:
    drv "library" ''
      read -r value < ${vendored}
      echo "$value" > "$out"
      echo ${revision} > "$compileLog"
    '' {
      inherit kind;
      __contentAddressed = true;
      outputs = ["out" "compileLog"];
    };
  binary = lib: drv "binary" ''read -r value < ${lib}; echo "$value" > "$out"'' {};
  package = bin: drv "package" ''read -r value < ${bin}; echo "$value ${revision}" > "$out"'' {};

  source = drv "source" ''echo source > "$out"'' {
    inherit revision;
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = builtins.hashString "sha256" "source\n";
  };
in rec {
  vendored = drv "vendored" ''read -r value < ${source}; echo "$value" > "$out"'' {};
  normalized = drv "normalized" ''read -r value < ${source}; echo "$value" > "$out"'' {__contentAddressed = true;};
  plain = drv "plain" ''echo ${revision} > "$out"'' {};
  first = library vendored "first";
  second = library vendored "second";
  firstBinary = binary first;
  secondBinary = binary second;
  firstPackage = package firstBinary;
  secondPackage = package secondBinary;
}
