use std/assert
use project.nu
use test-generated.nu
use test-feature-sets.nu

def main [baseline: path, bin: path, compare: path, seed: int, --dynamic] {
    print $"Comparing 10 crates with Cargo, seed ($seed), dynamic = ($dynamic)"
    let dir = $env.PWD | path join generated
    project generate $bin $baseline $dir $seed 10 --dynamic=$dynamic
    let result = test-generated check $dir $compare
    assert $result.ok $"($result.failed) ($result.tests)\n($result.report)"
    print $result.report

    mkdir features
    cd features
    test-feature-sets fixture $baseline --dynamic=$dynamic
    test-feature-sets test $env.TMPDIR $compare --dynamic=$dynamic
}
