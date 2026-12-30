#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use serde_json::{Value, json};

use crate::config::Config;
use crate::host::{self, Host};
use crate::info::{self, Dep};
use crate::invalid;
use crate::output::LinkArgTarget;
use crate::process::Process;
use crate::unit::{Kind, Mode, Target, Unit};

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect()
}

/// The debuginfo level of a profile, unless it has none.
pub fn debuginfo(profile: &Value) -> Option<String> {
    match &profile["debuginfo"] {
        Value::Number(level) if level.as_u64() == Some(0) => None,
        Value::Number(level) => Some(level.to_string()),
        Value::String(level) if level == "none" => None,
        Value::String(level) => Some(level.clone()),
        _ => None,
    }
}

/// The flags for a profile's optimization, panic, LTO, codegen units and debuginfo settings.
fn codegen_args(profile: &Value, lto: &[String]) -> io::Result<Vec<String>> {
    let mut args = Vec::new();
    let opt_level = profile["opt_level"].as_str().unwrap_or("0");
    if opt_level != "0" {
        args.extend(["-C".to_owned(), format!("opt-level={opt_level}")]);
    }
    let panic = profile["panic"].as_str().unwrap_or("unwind");
    if panic != "unwind" {
        args.extend(["-C".to_owned(), format!("panic={panic}")]);
    }
    if panic == "immediate-abort" {
        args.extend(["-Z".to_owned(), "unstable-options".to_owned()]);
    }
    for flag in lto {
        args.extend(["-C".to_owned(), flag.clone()]);
    }
    if !profile["codegen_backend"].is_null() {
        return Err(invalid(
            "baseline doesn't support codegen-backend".to_owned(),
        ));
    }
    if let Some(units) = profile["codegen_units"].as_u64() {
        args.extend(["-C".to_owned(), format!("codegen-units={units}")]);
    }
    if let Some(level) = debuginfo(profile) {
        args.extend(["-C".to_owned(), format!("debuginfo={level}")]);
        if let Some(split) = profile["split_debuginfo"].as_str() {
            args.extend(["-C".to_owned(), format!("split-debuginfo={split}")]);
        }
    }
    if !matches!(profile["trim_paths"].as_str(), None | Some("none")) {
        return Err(invalid("baseline doesn't support trim-paths".to_owned()));
    }
    Ok(args)
}

/// The flags for a profile's debug assertions and overflow checks, where they differ from what
/// rustc does at the profile's opt-level.
fn assertion_args(profile: &Value) -> Vec<&'static str> {
    let optimized = profile["opt_level"].as_str().unwrap_or("0") != "0";
    let debug_assertions = profile["debug_assertions"] == true;
    let overflow_checks = profile["overflow_checks"] == true;
    match (optimized, debug_assertions, overflow_checks) {
        (true, true, true) => vec!["-C", "debug-assertions=on"],
        (true, true, false) => vec!["-C", "debug-assertions=on", "-C", "overflow-checks=off"],
        (true, false, true) => vec!["-C", "overflow-checks=on"],
        (false, false, false) => vec!["-C", "debug-assertions=off"],
        (false, false, true) => vec!["-C", "debug-assertions=off", "-C", "overflow-checks=on"],
        (false, true, false) => vec!["-C", "overflow-checks=off"],
        (true, false, false) | (false, true, true) => Vec::new(),
    }
}

fn strip_args(profile: &Value) -> Vec<String> {
    let strip = profile["strip"]
        .as_object()
        .and_then(|strip| strip.values().next())
        .and_then(|inner| inner["Named"].as_str());
    match strip {
        Some(strip) => vec!["-C".to_owned(), format!("strip={strip}")],
        None => Vec::new(),
    }
}

fn applies_to(link_target: &LinkArgTarget, target: &Target, test: bool) -> bool {
    match link_target {
        LinkArgTarget::All => true,
        LinkArgTarget::Cdylib => !test && target.crate_types.iter().any(|kind| kind == "cdylib"),
        LinkArgTarget::Bin => target.kind == Kind::Bin,
        LinkArgTarget::SingleBin(name) => target.kind == Kind::Bin && target.name == *name,
        LinkArgTarget::Test => target.kind == Kind::Test,
        LinkArgTarget::Bench => target.kind == Kind::Bench,
        LinkArgTarget::Example => target.kind == Kind::Example && target.crate_types == ["bin"],
    }
}

fn allows_unused_pub(target: &Target, test: bool) -> bool {
    test && target.kind == Kind::Lib
}

/// The files rustc writes for a unit, by crate type.
fn files(target: &Target, test: bool, out: &Path, hash: &str) -> Vec<(String, PathBuf)> {
    let name = target.crate_name();
    let types = if test {
        vec!["bin".to_owned()]
    } else {
        target.crate_types.clone()
    };
    types
        .into_iter()
        .map(|kind| {
            let file = match kind.as_str() {
                "bin" => format!("{name}-{hash}"),
                "lib" | "rlib" => format!("lib{name}-{hash}.rlib"),
                "staticlib" => format!("lib{name}-{hash}.a"),
                _ => format!("lib{name}-{hash}.so"),
            };
            (kind, out.join(file))
        })
        .collect()
}

fn unique<'a>(items: impl IntoIterator<Item = &'a str>) -> Vec<&'a str> {
    let mut seen = HashSet::new();
    items
        .into_iter()
        .filter(|item| seen.insert(*item))
        .collect()
}

/// The environment cargo runs a test executable in. The runner sets the package directory to a
/// writable copy of it.
fn test_env(
    unit: &Unit,
    host: &Host,
    runs: &[&Dep],
    compiled: &[&Dep],
    native_dirs: Vec<String>,
) -> BTreeMap<String, String> {
    let mut process = Process::new("", unit.dir.clone());
    let mut search_path = native_dirs;
    search_path.extend(
        compiled
            .iter()
            .filter(|dep| dep.pairs("files").any(|(kind, _)| kind == "dylib"))
            .map(|dep| dep.out.clone()),
    );
    search_path.push(host.target_libdir.clone());
    process.env(host::DYLIB_PATH, search_path.join(":"));
    for run in runs {
        for (name, value) in run.pairs("env") {
            process.env(name, value);
        }
    }
    host::package_env(&mut process, unit);
    process.env
}

/// The units a unit depends on that are compiled, and the build script runs of its own package.
fn split<'a>(unit: &Unit, deps: &'a [Dep]) -> (Vec<&'a Dep>, Vec<&'a Dep>) {
    let compiled = deps.iter().filter(|dep| !dep.is_run()).collect();
    let runs = deps
        .iter()
        .filter(|dep| dep.is_run() && dep.package() == unit.package)
        .collect();
    (compiled, runs)
}

fn search_paths<'a>(compiled: &[&'a Dep]) -> Vec<&'a str> {
    unique(
        compiled
            .iter()
            .filter(|dep| dep.kind() != "build-script")
            .flat_map(|dep| {
                let inherited = (dep.info["procMacro"] != true).then(|| dep.strings("searchPaths"));
                std::iter::once(dep.out.as_str()).chain(inherited.into_iter().flatten())
            }),
    )
}

fn extern_name<'a>(unit: &'a Unit, dep: &'a Dep) -> &'a str {
    unit.entry["externs"][&dep.key]
        .as_str()
        .or_else(|| dep.info["crateName"].as_str())
        .unwrap_or_default()
}

fn unused_dependencies(
    unit: &Unit,
    target: &Target,
    compiled: &[&Dep],
    unused: &[String],
) -> BTreeMap<String, String> {
    if !unit.primary || unused.is_empty() {
        return BTreeMap::new();
    }
    compiled
        .iter()
        .filter_map(|dep| {
            let name = extern_name(unit, dep);
            if dep.package() == unit.package || !unused.iter().any(|ext| ext == name) {
                return None;
            }
            let package = dep.info["packageName"].as_str()?;
            let alias =
                unit.manifest
                    .dependency_name(target.kind == Kind::BuildScript, package, name)?;
            Some((alias, dep.key.clone()))
        })
        .collect()
}

fn extern_args(unit: &Unit, target: &Target, compiled: &[&Dep]) -> Vec<String> {
    let mut args = Vec::new();
    for dep in compiled {
        let name = extern_name(unit, dep);
        for file in dep.strings("linkable") {
            args.extend(["--extern".to_owned(), format!("{name}={file}")]);
        }
    }
    if target.crate_types.iter().any(|kind| kind == "proc-macro") {
        args.extend(["--extern".to_owned(), "proc_macro".to_owned()]);
    }
    args
}

fn has_link_directives(run: &Dep) -> bool {
    run.strings("libraryPaths").next().is_some()
        || run.strings("libraryLinks").next().is_some()
        || run.pairs("linkerArgs").next().is_some()
}

/// The build script runs whose libraries a unit links: its own package's, unless it's a build
/// script, and those of the units it links.
fn scripts<'a>(
    target: &Target,
    runs: &[&'a Dep],
    compiled: &[&'a Dep],
) -> io::Result<(Vec<&'a str>, Vec<Dep>)> {
    let own = runs
        .iter()
        .filter(|run| target.kind != Kind::BuildScript && has_link_directives(run))
        .map(|run| run.out.as_str());
    let inherited = compiled
        .iter()
        .filter(|dep| dep.info["forHost"] != true && dep.strings("linkable").next().is_some())
        .flat_map(|dep| dep.strings("toLink"));
    let to_link = unique(own.chain(inherited));
    let scripts = Dep::read(
        &to_link
            .iter()
            .map(|path| (String::new(), PathBuf::from(path)))
            .collect::<Vec<_>>(),
    )?;
    Ok((to_link, scripts))
}

struct LibraryPath<'a> {
    value: &'a str,
    kind: &'a str,
    dir: &'a str,
    owner: Option<&'a str>,
}

fn library_paths(scripts: &[Dep]) -> Vec<LibraryPath<'_>> {
    let mut paths = Vec::new();
    for script in scripts {
        let out = script.info["outDir"].as_str().unwrap_or_default();
        let package = script.info["packageName"].as_str();
        for value in script.strings("libraryPaths") {
            let (kind, dir) = value.split_once('=').unwrap_or(("", value));
            let owner = package.filter(|_| Path::new(dir).starts_with(out));
            paths.push(LibraryPath {
                value,
                kind,
                dir,
                owner,
            });
        }
    }
    paths.sort_by_key(|path| path.owner.is_none());
    paths
}

fn internal_dirs(paths: &[LibraryPath<'_>]) -> Vec<String> {
    paths
        .iter()
        .filter(|path| path.owner.is_some())
        .map(|path| path.dir.to_owned())
        .collect()
}

fn record_runtime_dirs(
    info: &mut Value,
    target: &Target,
    dylib: Option<&Path>,
    compiled: &[&Dep],
    paths: &[LibraryPath<'_>],
) {
    if target.for_host() {
        let native = internal_dirs(paths);
        if !native.is_empty() {
            info["nativeDirs"] = native.into();
        }
        if target.kind != Kind::BuildScript {
            return;
        }
    } else if !target.is_linkable() {
        return;
    }

    let own = dylib.map(Path::to_string_lossy);
    let dirs = unique(
        own.as_deref()
            .into_iter()
            .chain(compiled.iter().flat_map(|dep| dep.strings("dylibDirs"))),
    );
    if !dirs.is_empty() {
        info["dylibDirs"] = dirs.into();
    }
}

fn proc_macro_env(rustc: &mut Process, compiled: &[&Dep]) -> io::Result<()> {
    let dirs = unique(
        compiled
            .iter()
            .filter(|dep| dep.info["procMacro"] == true)
            .flat_map(|dep| dep.strings("nativeDirs")),
    );
    if !dirs.is_empty() {
        host::set_dylib_path(rustc, [], dirs)?;
    }
    Ok(())
}

fn doctest_paths<'a>(paths: &[LibraryPath<'a>]) -> Vec<&'a str> {
    let mut sorted = paths.iter().collect::<Vec<_>>();
    sorted.sort_by_key(|path| (path.kind, path.owner.is_none(), path.owner, path.value));
    unique(sorted.into_iter().map(|path| path.value))
}

/// The cfgs of a unit's features, and the cfgs rustc should expect.
fn feature_args(unit: &Unit) -> Vec<String> {
    let mut args = Vec::new();
    for feature in unit.features() {
        args.extend(["--cfg".to_owned(), format!("feature=\"{feature}\"")]);
    }
    let declared: Vec<String> = unit
        .manifest
        .features
        .iter()
        .map(|feature| format!("\"{feature}\""))
        .collect();
    args.extend([
        "--check-cfg".to_owned(),
        "cfg(docsrs,test)".to_owned(),
        "--check-cfg".to_owned(),
        format!("cfg(feature, values({}))", declared.join(", ")),
    ]);
    args
}

fn lto_args(unit: &Unit) -> Vec<String> {
    let lto = match unit.entry.get("lto") {
        Some(lto) => strings(lto),
        None => vec!["embed-bitcode=no".to_owned()],
    };
    lto.into_iter()
        .flat_map(|flag| ["-C".to_owned(), flag])
        .collect()
}

/// The rustc input and working directory of a unit's target: workspace packages are compiled from
/// the workspace root, like cargo does.
fn input(unit: &Unit, target: &Target) -> io::Result<(PathBuf, PathBuf)> {
    let source = unit.dir.join(&target.path);
    Ok(match &unit.root {
        Some(root) => (
            source
                .strip_prefix(root)
                .map_err(|_| {
                    invalid(format!(
                        "{} is outside of {}",
                        source.display(),
                        root.display()
                    ))
                })?
                .to_path_buf(),
            root.clone(),
        ),
        None => (source, unit.dir.clone()),
    })
}

fn remap_working_directory(rustc: &mut Process) -> io::Result<()> {
    // rustc records the working directory even for relative inputs. Its last matching
    // rule wins, so protect absolute source paths (including file!()) from that remap.
    let mut children = Vec::new();
    for entry in fs::read_dir(&rustc.cwd)? {
        let path = entry?.path();
        let Some(path) = path.to_str() else {
            return Ok(());
        };
        if path.contains('=') || path.chars().any(char::is_control) || children.len() == 128 {
            return Ok(());
        }
        children.push(format!("--remap-path-prefix={path}={path}"));
    }
    children.sort_unstable();
    rustc.arg(format!(
        "--remap-path-prefix={}=/workspace",
        rustc.cwd.display()
    ));
    rustc.args(children);
    Ok(())
}

/// Compiles a unit with rustc, passing what cargo passes.
pub fn compile(unit: &Unit, config: &Config, host: &Host, out: &Path) -> io::Result<()> {
    let target = unit.target()?;
    let deps = Dep::read(&unit.deps)?;
    let test = unit.mode == Mode::Test;
    let hash = unit.metadata.clone().unwrap_or_else(|| info::hash(out));
    let crate_name = target.crate_name();
    let profile = &unit.profile;

    let (input, cwd) = input(unit, &target)?;
    let mut rustc = Process::new("rustc", cwd);
    host::package_env(&mut rustc, unit);
    if target.is_executable() {
        rustc.env("CARGO_BIN_NAME", &target.name);
    }
    rustc.env("CARGO_CRATE_NAME", &crate_name);

    rustc
        .args(["--crate-name", &crate_name])
        .arg(format!("--edition={}", target.edition))
        .arg(input.to_string_lossy())
        .args(["--error-format=json", "--json=unused-externs-silent"]);
    if !test {
        for kind in &target.crate_types {
            rustc.args(["--crate-type", kind]);
        }
    }
    let upstream_objects = test
        || target
            .crate_types
            .iter()
            .any(|kind| !matches!(kind.as_str(), "lib" | "rlib"));
    let embed_metadata = config.embed_metadata().unwrap_or(!host.nightly);
    let separate_metadata = !embed_metadata
        && unit.mode == Mode::Build
        && matches!(target.kind, Kind::Lib | Kind::Example)
        && target
            .crate_types
            .iter()
            .any(|kind| matches!(kind.as_str(), "lib" | "rlib" | "dylib"));
    if separate_metadata {
        rustc.args(["--emit=dep-info,metadata,link", "-Z", "embed-metadata=no"]);
    } else if upstream_objects || !embed_metadata {
        rustc.arg("--emit=dep-info,link");
    } else {
        rustc.arg("--emit=dep-info,metadata,link");
    }
    let dylib = !test && target.crate_types.iter().any(|kind| kind == "dylib");
    if (target.for_host() && target.kind != Kind::BuildScript) || (dylib && !unit.primary) {
        rustc.args(["-C", "prefer-dynamic"]);
    }
    let lto = match unit.entry.get("lto") {
        Some(lto) => strings(lto),
        None => vec!["embed-bitcode=no".to_owned()],
    };
    if unit.metadata.is_some() {
        remap_working_directory(&mut rustc)?;
    }
    rustc.args(codegen_args(profile, &lto)?);
    rustc.args(unit.manifest.lint_flags.iter().cloned());
    rustc.args(strings(&profile["rustflags"]));
    rustc.args(assertion_args(profile));
    if test && unit.manifest.harness(target.kind.name(), &target.name) {
        rustc.arg("--test");
        if matches!(profile["panic"].as_str(), Some("abort" | "immediate-abort")) {
            rustc.args(["-Z", "panic-abort-tests"]);
        }
    } else if test {
        rustc.args(["--cfg", "test"]);
    }
    rustc.args(feature_args(unit));
    rustc
        .arg("-C")
        .arg(format!("metadata={hash}"))
        .arg("-C")
        .arg(format!("extra-filename=-{hash}"));
    if profile["rpath"] == true {
        rustc.args(["-C", "rpath"]);
    }
    rustc.arg("--out-dir").arg(out.to_string_lossy());
    rustc.args(strip_args(profile));

    let (compiled, runs) = split(unit, &deps);
    let search_paths = search_paths(&compiled);
    for path in &search_paths {
        rustc.arg("-L").arg(format!("dependency={path}"));
    }
    if let Some(run) = runs.first() {
        rustc.env("OUT_DIR", run.info["outDir"].as_str().unwrap_or_default());
    }
    rustc.args(extern_args(unit, &target, &compiled));
    let mut bin_env = BTreeMap::new();
    if matches!(target.kind, Kind::Test | Kind::Bench) {
        for dep in &compiled {
            if dep.kind() == "bin" && dep.package() == unit.package {
                let name = dep.info["name"].as_str().unwrap_or_default();
                let path = dep.info["bin"].as_str().unwrap_or_default();
                bin_env.insert(format!("CARGO_BIN_EXE_{name}"), path.to_owned());
            }
        }
        for name in unit.manifest.declared_bins() {
            bin_env
                .entry(format!("CARGO_BIN_EXE_{name}"))
                .or_insert_with(|| out.join(name).to_string_lossy().into_owned());
        }
        rustc.env_defaults(&bin_env);
        rustc.env("CARGO_TARGET_TMPDIR", "/tmp");
    }
    if unit.root.is_none() {
        rustc.args(["--cap-lints", "warn"]);
    }
    rustc.args(host.rustflags.iter().cloned());
    if unit.entry["framePointers"] == true {
        rustc.args(["-Cforce-frame-pointers=yes", "-Cstrip=none"]);
    }
    if host.library_tests_allow_unused_pub && allows_unused_pub(&target, test) {
        rustc.arg("-Adead_code_pub_in_binary");
    }
    if unit.primary {
        rustc.env("CARGO_PRIMARY_PACKAGE", "1");
    }
    rustc.arg("--force-warn=unused_crate_dependencies");

    let (to_link, scripts) = scripts(&target, &runs, &compiled)?;
    let library_paths = library_paths(&scripts);
    for path in &library_paths {
        rustc.args(["-L", path.value]);
    }
    let pass_l_flag = target.kind == Kind::Lib || !unit.manifest.has_lib;
    for script in &scripts {
        let own = script.package() == unit.package;
        if own && pass_l_flag {
            for name in script.strings("libraryLinks") {
                rustc.args(["-l", name]);
            }
        }
        for (link_target, arg) in script.pairs("linkerArgs") {
            let link_target = LinkArgTarget::from_json(link_target)?;
            if applies_to(&link_target, &target, test)
                && (own || link_target == LinkArgTarget::Cdylib)
            {
                rustc.arg("-C").arg(format!("link-arg={arg}"));
            }
        }
    }
    rustc.env_defaults(&host.env);
    proc_macro_env(&mut rustc, &compiled)?;
    for run in &runs {
        for cfg in run.strings("cfgs") {
            rustc.args(["--cfg", cfg]);
        }
        for check_cfg in run.strings("checkCfgs") {
            rustc.args(["--check-cfg", check_cfg]);
        }
        for (name, value) in run.pairs("env") {
            rustc.env(name, value);
        }
    }

    let line = rustc.line();
    eprintln!("{line}");
    fs::create_dir_all(out)?;
    let unused = rustc.compile()?;

    let mut files = files(&target, test, out, &hash);
    if !test && target.kind == Kind::Bin {
        let dir = out.join("bin");
        fs::create_dir(&dir)?;
        for (kind, file) in &mut files {
            if kind == "bin" {
                let named = dir.join(&target.name);
                fs::rename(&*file, &named)?;
                *file = named;
            }
        }
    }
    let path = |kinds: &[&str]| -> Vec<String> {
        files
            .iter()
            .filter(|(kind, _)| kinds.contains(&kind.as_str()))
            .map(|(_, file)| file.to_string_lossy().into_owned())
            .collect()
    };
    let mut linkable = if target.is_linkable() && !test {
        path(&["lib", "rlib", "dylib", "proc-macro"])
    } else {
        Vec::new()
    };
    if separate_metadata && !linkable.is_empty() {
        linkable.push(
            out.join(format!("lib{crate_name}-{hash}.rmeta"))
                .to_string_lossy()
                .into_owned(),
        );
    }
    let (env, defaults) = if test {
        let mut env = test_env(unit, host, &runs, &compiled, internal_dirs(&library_paths));
        env.extend(bin_env);
        let mut defaults = BTreeMap::new();
        for (name, value, force) in config.variables() {
            let target = if *force { &mut env } else { &mut defaults };
            target.entry(name.clone()).or_insert_with(|| value.clone());
        }
        (env, defaults)
    } else {
        (BTreeMap::new(), BTreeMap::new())
    };
    let mut info = json!({
        "package": unit.package,
        "packageName": unit.manifest.name,
        "unused": unused_dependencies(unit, &target, &compiled, &unused),
        "kind": target.kind.name(),
        "name": target.name,
        "crateName": crate_name,
        "forHost": target.for_host(),
        "procMacro": target.crate_types.iter().any(|kind| kind == "proc-macro"),
        "linkable": linkable,
        "bin": path(&["bin"]).first(),
        "files": files
            .iter()
            .map(|(kind, file)| json!([kind, file.to_string_lossy()]))
            .collect::<Vec<_>>(),
        "searchPaths": search_paths,
        "toLink": to_link,
        "testEnv": env,
        "testEnvDefaults": defaults,
    });
    if !test {
        record_runtime_dirs(
            &mut info,
            &target,
            dylib.then_some(out),
            &compiled,
            &library_paths,
        );
    }
    let line = match (&unit.metadata, &unit.root) {
        (Some(_), Some(root)) => line.replace(root.to_string_lossy().as_ref(), "/workspace"),
        _ => line,
    };
    info::write(unit, out, &info, &line)
}

/// Runs the doctests of a library with rustdoc, passing what cargo passes.
pub fn doctest(unit: &Unit, host: &Host, out: &Path) -> io::Result<()> {
    let target = unit.target()?;
    let deps = Dep::read(&unit.deps)?;
    let (compiled, runs) = split(unit, &deps);
    let crate_name = target.crate_name();
    let (input, cwd) = input(unit, &target)?;
    let scripts = Dep::read(
        &unit
            .scripts
            .iter()
            .map(|out| (String::new(), out.clone()))
            .collect::<Vec<_>>(),
    )?;
    let library_paths = library_paths(&scripts);
    let native_dirs = doctest_paths(&library_paths);

    let mut rustdoc = Process::new("rustdoc", cwd);
    let internal = internal_dirs(&library_paths);
    for (name, value) in test_env(unit, host, &runs, &compiled, internal) {
        rustdoc.env(name, value);
    }
    rustdoc.env("CARGO_CRATE_NAME", &crate_name);
    if let Some(run) = runs.first() {
        rustdoc.env("OUT_DIR", run.info["outDir"].as_str().unwrap_or_default());
    }

    rustdoc.arg(format!("--edition={}", target.edition));
    for kind in &target.crate_types {
        rustdoc.args(["--crate-type", kind]);
    }
    rustdoc
        .args(["--color", "never", "--crate-name", &crate_name, "--test"])
        .arg(input.to_string_lossy())
        .arg("--test-run-directory")
        .arg(unit.dir.to_string_lossy());
    let panic = unit.profile["panic"].as_str().unwrap_or("unwind");
    if panic != "unwind" {
        rustdoc.arg("-C").arg(format!("panic={panic}"));
    }
    for path in native_dirs {
        rustdoc.args(["-L", path]);
    }
    rustdoc.args(unit.manifest.lint_flags.iter().cloned());
    rustdoc.args(extern_args(unit, &target, &compiled));
    for path in search_paths(&compiled) {
        rustdoc.arg("-L").arg(format!("dependency={path}"));
    }
    rustdoc.args(lto_args(unit));
    rustdoc.args(feature_args(unit));
    for run in &runs {
        for cfg in run.strings("cfgs") {
            rustdoc.args(["--cfg", cfg]);
        }
        for check_cfg in run.strings("checkCfgs") {
            rustdoc.args(["--check-cfg", check_cfg]);
        }
        for (link_target, arg) in run.pairs("linkerArgs") {
            if applies_to(&LinkArgTarget::from_json(link_target)?, &target, true) {
                rustdoc.arg("-C").arg(format!("link-arg={arg}"));
            }
        }
    }
    rustdoc.args(["--error-format", "human"]);

    rustdoc.env_defaults(&host.env);
    let line = rustdoc.line();
    eprintln!("{line}");
    fs::create_dir_all(out)?;
    rustdoc.output(Stdio::inherit())?;
    let info = json!({
        "package": unit.package,
        "kind": "doctest",
        "name": target.name,
        "crateName": crate_name,
    });
    info::write(unit, out, &info, &line)
}
