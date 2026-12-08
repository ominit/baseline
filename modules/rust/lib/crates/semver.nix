{lib}: let
  number = part:
    if part == null || builtins.elem part ["*" "x" "X"]
    then null
    else lib.toInt part;

  parseVersion = version: let
    parts = builtins.match "([0-9]+)\\.([0-9]+)\\.([0-9]+)(-([^+]*))?(\\+.*)?" version;
  in
    if parts == null
    then throw "baseline: cannot parse version ${version}"
    else {
      triple = map lib.toInt (lib.sublist 0 3 parts);
      pre = builtins.elemAt parts 4;
    };

  compareTriples = a: b:
    if a == []
    then 0
    else if builtins.head a != builtins.head b
    then
      (
        if builtins.head a < builtins.head b
        then -1
        else 1
      )
    else compareTriples (builtins.tail a) (builtins.tail b);

  comparePre = a: b:
    if a == b
    then 0
    else if a == null
    then 1
    else if b == null
    then -1
    else if a < b
    then -1
    else 1;

  compare = a: b: let
    triples = compareTriples a.triple b.triple;
  in
    if triples != 0
    then triples
    else comparePre a.pre b.pre;

  parseComparator = text: let
    parts = builtins.match "[[:space:]]*(=|\\^|~|>=|<=|>|<)?[[:space:]]*([0-9]+|\\*|x|X)(\\.([0-9]+|\\*|x|X))?(\\.([0-9]+|\\*|x|X))?(-([^+]*))?(\\+.*)?[[:space:]]*" text;
  in
    if parts == null
    then throw "baseline: cannot parse version requirement ${text}"
    else {
      op = builtins.elemAt parts 0;
      major = number (builtins.elemAt parts 1);
      minor = number (builtins.elemAt parts 3);
      patch = number (builtins.elemAt parts 5);
      pre = builtins.elemAt parts 7;
    };

  zeroed = c: {
    triple = map (part:
      if part == null
      then 0
      else part) [c.major c.minor c.patch];
    inherit (c) pre;
  };

  # The first version past everything the partial version `c` names, e.g. 1.3.0 for 1.2.
  bumped = c:
    if c.minor == null
    then {
      triple = [(c.major + 1) 0 0];
      pre = null;
    }
    else if c.patch == null
    then {
      triple = [c.major (c.minor + 1) 0];
      pre = null;
    }
    else zeroed c;

  atLeast = c: v: compare v (zeroed c) >= 0;
  upTo = c: v:
    if c.patch == null
    then compare v (bumped c) < 0
    else compare v (zeroed c) <= 0;
  sameMajor = c: v: builtins.elemAt v.triple 0 == c.major;
  sameMinor = c: v: sameMajor c v && builtins.elemAt v.triple 1 == c.minor;

  matchesComparator = c: v: let
    op =
      if c.op == null
      then "^"
      else c.op;
  in
    if c.major == null
    then true
    else if op == "="
    then atLeast c v && upTo c v
    else if op == ">="
    then atLeast c v
    else if op == ">"
    then compare v (bumped c) >= 0 && (c.patch == null || compare v (zeroed c) > 0)
    else if op == "<"
    then compare v (zeroed c) < 0
    else if op == "<="
    then upTo c v
    else if op == "~"
    then
      atLeast c v
      && (
        if c.minor == null
        then sameMajor c v
        else sameMinor c v
      )
    else if c.major > 0 || c.minor == null
    then atLeast c v && sameMajor c v
    else if c.minor > 0 || c.patch == null
    then atLeast c v && sameMinor c v
    else atLeast c v && upTo c v;

  allowsPre = c: v: c.pre != null && c.major != null && (zeroed c).triple == v.triple;
in {
  # Whether `version` satisfies the requirement `req`, like cargo's semver crate: a pre-release only
  # matches a comparator with a pre-release of the same version.
  matches = req: version: let
    v = parseVersion version;
    comparators = map parseComparator (builtins.filter (text: builtins.match "[[:space:]]*" text == null) (lib.splitString "," req));
  in
    builtins.all (c: matchesComparator c v) comparators
    && (v.pre == null || builtins.any (c: allowsPre c v) comparators);

  # `version` without its pre-release and build metadata.
  release = version: lib.concatMapStringsSep "." toString (parseVersion version).triple;
}
