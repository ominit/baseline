#[cfg(test)]
mod tests;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value, json};

use super::{intern, invalid};

/// A package that units are compiled from: the key it has in the lock, its name and edition, and
/// its directory.
pub struct Package {
    pub key: String,
    pub name: String,
    pub edition: String,
    pub dir: PathBuf,
}

const LIB_KINDS: [&str; 6] = ["lib", "cdylib", "dylib", "rlib", "staticlib", "proc-macro"];

/// The path of a target's source relative to the directory of its package.
fn relative(target: &Value, dir: &Path) -> io::Result<String> {
    let path = Path::new(target["src_path"].as_str().unwrap_or_default()).canonicalize()?;
    path.strip_prefix(dir)
        .map(|path| path.to_string_lossy().into_owned())
        .map_err(|_| {
            invalid(format!(
                "{} is outside of {}",
                path.display(),
                dir.display()
            ))
        })
}

fn strings(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect()
}

fn dependencies(unit: &Value) -> impl Iterator<Item = &Value> {
    unit["dependencies"].as_array().into_iter().flatten()
}

fn as_index(value: &Value) -> io::Result<usize> {
    value
        .as_u64()
        .and_then(|index| usize::try_from(index).ok())
        .ok_or_else(|| invalid(format!("{value} isn't the index of a unit")))
}

fn index(dependency: &Value) -> io::Result<usize> {
    as_index(&dependency["index"])
}

fn is_proc_macro(unit: &Value) -> bool {
    strings(&unit["target"]["crate_types"]).contains(&"proc-macro")
}

/// The units that are compiled to run during the build: the proc-macros other units depend on, and
/// everything a build script or a proc-macro depends on.
fn host_units(units: &[Value]) -> io::Result<BTreeSet<usize>> {
    let mut pending = Vec::new();
    for unit in units {
        let target = &unit["target"];
        let build_script = strings(&target["kind"]) == ["custom-build"] && unit["mode"] == "build";
        let proc_macro = is_proc_macro(unit);
        for dependency in dependencies(unit) {
            let index = index(dependency)?;
            let dep = units
                .get(index)
                .ok_or_else(|| invalid(format!("no unit {index}")))?;
            if build_script
                || is_proc_macro(dep)
                || (proc_macro && dep["mode"] != "run-custom-build")
            {
                pending.push(index);
            }
        }
    }
    let mut host = BTreeSet::new();
    while let Some(unit) = pending.pop() {
        if host.insert(unit) {
            let unit = units
                .get(unit)
                .ok_or_else(|| invalid(format!("no unit {unit}")))?;
            for dependency in dependencies(unit) {
                pending.push(index(dependency)?);
            }
        }
    }
    Ok(host)
}

fn package<'a>(unit: &Value, packages: &'a HashMap<String, Package>) -> io::Result<&'a Package> {
    let id = unit["pkg_id"].as_str().unwrap_or_default();
    packages
        .get(id)
        .ok_or_else(|| invalid(format!("cargo metadata has no package {id}")))
}

/// The key of a unit: its package and target, what cargo does with it if that isn't compiling,
/// and whether it runs during the build.
fn key(unit: &Value, host: bool, packages: &HashMap<String, Package>) -> io::Result<String> {
    let mode = match unit["mode"].as_str().unwrap_or_default() {
        "build" => "",
        "run-custom-build" => " run",
        "test" => " test",
        "doctest" => " doctest",
        other => return Err(invalid(format!("units of mode {other} aren't supported"))),
    };
    let target = &unit["target"];
    let kinds = strings(&target["kind"]);
    let name = if kinds == ["custom-build"] {
        "build-script".to_owned()
    } else if kinds.iter().any(|kind| LIB_KINDS.contains(kind)) {
        "lib".to_owned()
    } else {
        format!(
            "{}:{}",
            kinds.first().unwrap_or(&""),
            target["name"].as_str().unwrap_or_default()
        )
    };
    let host = if host { " host" } else { "" };
    Ok(format!(
        "{} {name}{mode}{host}",
        package(unit, packages)?.key
    ))
}

fn distinguish_panic_variants(units: &[Value], keys: &mut [String]) {
    let mut unwind = HashSet::new();
    let mut abort = Vec::new();
    for (unit, key) in units.iter().zip(keys) {
        if !key.ends_with(" lib") {
            continue;
        }
        if matches!(
            unit["profile"]["panic"].as_str(),
            Some("abort" | "immediate-abort")
        ) {
            abort.push(key);
        } else {
            unwind.insert(key.as_str());
        }
    }
    for key in abort {
        if unwind.contains(key.as_str()) {
            key.push_str(" abort");
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Lto<'a> {
    Run(Option<&'a str>),
    Off,
    OnlyBitcode,
    ObjectAndBitcode,
    OnlyObject,
}

impl Lto<'_> {
    fn codegen(self) -> Vec<String> {
        match self {
            Lto::Run(None) => vec!["lto".to_owned()],
            Lto::Run(Some(name)) => vec![format!("lto={name}")],
            Lto::Off => vec!["lto=off".to_owned(), "embed-bitcode=no".to_owned()],
            Lto::OnlyBitcode => vec!["linker-plugin-lto".to_owned()],
            Lto::ObjectAndBitcode => Vec::new(),
            Lto::OnlyObject => vec!["embed-bitcode=no".to_owned()],
        }
    }
}

fn for_host(unit: &Value) -> bool {
    strings(&unit["target"]["kind"]) == ["custom-build"]
        || strings(&unit["target"]["crate_types"]).contains(&"proc-macro")
}

fn crate_types(unit: &Value) -> Vec<&str> {
    if matches!(unit["mode"].as_str(), Some("test" | "doctest")) {
        vec!["bin"]
    } else {
        strings(&unit["target"]["crate_types"])
    }
}

fn can_lto(crate_type: &str) -> bool {
    matches!(crate_type, "bin" | "staticlib" | "cdylib")
}

fn needs_object(crate_types: &[&str]) -> bool {
    crate_types.iter().any(|crate_type| {
        can_lto(crate_type) || matches!(*crate_type, "dylib" | "cdylib" | "proc-macro")
    })
}

fn lto_when_needs_object<'a>(crate_types: &[&str]) -> Lto<'a> {
    if crate_types.iter().all(|crate_type| *crate_type == "dylib") {
        Lto::OnlyObject
    } else {
        Lto::ObjectAndBitcode
    }
}

/// The LTO setting of each unit, which cargo works out from the profiles of the units that link
/// it, starting at the roots.
fn ltos<'a>(units: &'a [Value], roots: &[usize]) -> io::Result<Vec<Option<Lto<'a>>>> {
    let profile = |unit: &'a Value| unit["profile"]["lto"].as_str().unwrap_or("false");
    let mut ltos: Vec<Option<Lto>> = vec![None; units.len()];
    let mut pending: Vec<(usize, Lto)> = roots
        .iter()
        .map(|&root| {
            let unit = &units[root];
            let crate_types = strings(&unit["target"]["crate_types"]);
            let lto = match profile(unit) {
                "false" => Lto::OnlyObject,
                "off" => Lto::Off,
                _ if for_host(unit) => Lto::OnlyObject,
                _ if needs_object(&crate_types) => lto_when_needs_object(&crate_types),
                _ => Lto::OnlyBitcode,
            };
            (root, lto)
        })
        .collect();
    while let Some((position, parent)) = pending.pop() {
        let unit = units
            .get(position)
            .ok_or_else(|| invalid(format!("no unit {position}")))?;
        let crate_types = crate_types(unit);
        let lto = if for_host(unit) {
            Lto::OnlyObject
        } else if crate_types.iter().all(|crate_type| can_lto(crate_type)) {
            match profile(unit) {
                "false" => Lto::OnlyObject,
                "true" => Lto::Run(None),
                "off" => Lto::Off,
                name => Lto::Run(Some(name)),
            }
        } else {
            match (parent, needs_object(&crate_types)) {
                (Lto::Run(_), false) => Lto::OnlyBitcode,
                (Lto::Run(_) | Lto::OnlyBitcode, true) => lto_when_needs_object(&crate_types),
                (Lto::Off, _) => Lto::Off,
                _ => parent,
            }
        };
        let merged = match (lto, ltos[position]) {
            (lto, None) => lto,
            (lto, Some(existing)) => {
                let merged = match (lto, existing) {
                    (Lto::OnlyBitcode, Lto::OnlyBitcode) => Lto::OnlyBitcode,
                    (Lto::OnlyObject, Lto::OnlyObject) => Lto::OnlyObject,
                    (Lto::Run(name), _) | (_, Lto::Run(name)) => Lto::Run(name),
                    (Lto::Off, _) | (_, Lto::Off) => Lto::Off,
                    _ => Lto::ObjectAndBitcode,
                };
                if merged == existing {
                    continue;
                }
                merged
            }
        };
        ltos[position] = Some(merged);
        for dependency in dependencies(unit) {
            pending.push((index(dependency)?, merged));
        }
    }
    Ok(ltos)
}

/// The key of a unit's profile in `profiles`, adding the profile if it's new. A profile is named
/// after the profile it comes from, since cargo adjusts the named profile for some units. Whether
/// a unit builds incrementally is left out: builds in Nix never do, and cargo decides it from the
/// environment, such as `CI`.
fn profile(unit: &Value, profiles: &mut Map<String, Value>) -> io::Result<String> {
    let mut settings = unit["profile"]
        .as_object()
        .cloned()
        .ok_or_else(|| invalid(format!("a unit has no profile: {unit}")))?;
    let name = settings
        .remove("name")
        .and_then(|name| name.as_str().map(str::to_owned))
        .unwrap_or_default();
    settings.remove("incremental");
    settings.retain(|_, value| !value.is_null());
    intern(profiles, &name, settings.into())
}

/// What a target is: `lib`, `build-script`, or the kind of an executable target.
fn class(target: &Value) -> &str {
    let kinds = strings(&target["kind"]);
    if kinds == ["custom-build"] {
        "build-script"
    } else if kinds.iter().any(|kind| LIB_KINDS.contains(kind)) {
        "lib"
    } else {
        kinds.first().copied().unwrap_or_default()
    }
}

/// The name, crate types and source path cargo gives a target that its manifest says nothing
/// more about. An executable is named in its unit's key.
fn defaults(target: &Value, package: &Package) -> (String, &'static str, String) {
    let name = target["name"].as_str().unwrap_or_default();
    match class(target) {
        "lib" => (
            package.name.replace('-', "_"),
            "lib",
            "src/lib.rs".to_owned(),
        ),
        "build-script" => (
            "build-script-build".to_owned(),
            "bin",
            "build.rs".to_owned(),
        ),
        "bin" if name == package.name => (name.to_owned(), "bin", "src/main.rs".to_owned()),
        "bin" => (name.to_owned(), "bin", format!("src/bin/{name}.rs")),
        "test" => (name.to_owned(), "bin", format!("tests/{name}.rs")),
        "bench" => (name.to_owned(), "bin", format!("benches/{name}.rs")),
        "example" => (name.to_owned(), "bin", format!("examples/{name}.rs")),
        _ => (name.to_owned(), "bin", String::new()),
    }
}

/// A unit's entry, leaving out what `defaults` gives, the package's edition, and the name a
/// dependency has when its crate isn't renamed.
fn entry(
    unit: &Value,
    units: &[Value],
    keys: &[String],
    lto: Option<Lto>,
    packages: &HashMap<String, Package>,
    profiles: &mut Map<String, Value>,
) -> io::Result<Value> {
    let mut entry = Map::new();
    entry.insert("profile".to_owned(), profile(unit, profiles)?.into());
    if unit["mode"] != "run-custom-build" {
        let target = &unit["target"];
        let package = package(unit, packages)?;
        let (name, crate_type, path) = defaults(target, package);
        if target["name"] != name.as_str() {
            entry.insert("name".to_owned(), target["name"].clone());
        }
        if strings(&target["crate_types"]) != [crate_type] {
            entry.insert("crateTypes".to_owned(), target["crate_types"].clone());
        }
        let relative = relative(target, &package.dir)?;
        if relative != path {
            entry.insert("path".to_owned(), relative.into());
        }
        if target["edition"] != package.edition.as_str() {
            entry.insert("edition".to_owned(), target["edition"].clone());
        }
        let lto = lto
            .ok_or_else(|| invalid(format!("no root depends on {}", target["name"])))?
            .codegen();
        if lto != ["embed-bitcode=no"] {
            entry.insert("lto".to_owned(), lto.into());
        }
    }
    if !strings(&unit["features"]).is_empty() {
        entry.insert("features".to_owned(), unit["features"].clone());
    }
    let mut deps = Vec::new();
    let mut externs = Map::new();
    for dependency in dependencies(unit) {
        for flag in ["public", "noprelude", "nounused"] {
            if dependency[flag] == true {
                return Err(invalid(format!("{flag} dependencies aren't supported")));
            }
        }
        let index = index(dependency)?;
        let key = keys
            .get(index)
            .ok_or_else(|| invalid(format!("no unit {index}")))?;
        if deps.contains(key) {
            return Err(invalid(format!("a unit depends twice on {key}")));
        }
        deps.push(key.clone());
        let crate_name = units[index]["target"]["name"]
            .as_str()
            .unwrap_or_default()
            .replace('-', "_");
        if dependency["extern_crate_name"] != crate_name.as_str() {
            externs.insert(key.clone(), dependency["extern_crate_name"].clone());
        }
    }
    if !deps.is_empty() {
        deps.sort();
        entry.insert("deps".to_owned(), deps.into());
    }
    if !externs.is_empty() {
        entry.insert("externs".to_owned(), externs.into());
    }
    Ok(entry.into())
}

/// The units of a graph from `cargo --unit-graph`, keyed by `key`, and the keys of its roots. Their
/// profiles are added to `profiles`.
pub fn graph(
    graph: &Value,
    packages: &HashMap<String, Package>,
    profiles: &mut Map<String, Value>,
) -> io::Result<Value> {
    if graph["version"] != 1 {
        return Err(invalid(format!(
            "unit graph version {} isn't supported",
            graph["version"]
        )));
    }
    let units = graph["units"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    if let Some(unit) = units.iter().find(|unit| !unit["platform"].is_null()) {
        return Err(invalid(format!(
            "units are built for {}, but only builds for the host are supported",
            unit["platform"]
        )));
    }
    let roots = graph["roots"]
        .as_array()
        .into_iter()
        .flatten()
        .map(as_index)
        .collect::<io::Result<Vec<_>>>()?;
    let ltos = ltos(units, &roots)?;
    let host = host_units(units)?;
    let mut keys = units
        .iter()
        .enumerate()
        .map(|(index, unit)| key(unit, host.contains(&index), packages))
        .collect::<io::Result<Vec<_>>>()?;
    distinguish_panic_variants(units, &mut keys);

    let mut entries = Map::new();
    for ((unit, key), lto) in units.iter().zip(&keys).zip(ltos) {
        if entries
            .insert(
                key.clone(),
                entry(unit, units, &keys, lto, packages, profiles)?,
            )
            .is_some()
        {
            return Err(invalid(format!("two units have the key {key}")));
        }
    }
    let roots: Vec<&String> = roots
        .into_iter()
        .map(|root| {
            keys.get(root)
                .ok_or_else(|| invalid(format!("no unit {root}")))
        })
        .collect::<io::Result<_>>()?;
    Ok(json!({"roots": roots, "units": entries}))
}
