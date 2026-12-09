use std::io;

use toml::Table;

use super::invalid;

/// A package of Cargo.lock.
#[derive(Debug, PartialEq, Eq)]
pub struct Locked {
    pub name: String,
    pub version: String,
    pub source: Option<String>,
}

pub fn read(text: &str) -> io::Result<Vec<Locked>> {
    let lock: Table = text
        .parse()
        .map_err(|error| invalid(format!("Cargo.lock: {error}")))?;
    fn field<'a>(package: &'a Table, key: &str) -> Option<&'a str> {
        package.get(key).and_then(|value| value.as_str())
    }
    lock.get("package")
        .and_then(|packages| packages.as_array())
        .into_iter()
        .flatten()
        .map(|package| {
            let package = package
                .as_table()
                .ok_or_else(|| invalid("Cargo.lock: a package isn't a table".to_owned()))?;
            let (Some(name), Some(version)) = (field(package, "name"), field(package, "version"))
            else {
                return Err(invalid(
                    "Cargo.lock: a package has no name or version".to_owned(),
                ));
            };
            Ok(Locked {
                name: name.to_owned(),
                version: version.to_owned(),
                source: field(package, "source").map(str::to_owned),
            })
        })
        .collect()
}

/// The URL and revision Nix fetches a git source from: the `rev` query parameter if there is one,
/// else the commit after `#`.
pub fn git_checkout(source: &str) -> Option<(String, String)> {
    let source = source.strip_prefix("git+")?;
    let (source, commit) = source.split_once('#').unwrap_or((source, ""));
    let (url, query) = source.split_once('?').unwrap_or((source, ""));
    let rev = query
        .split('&')
        .find_map(|pair| pair.strip_prefix("rev="))
        .unwrap_or(commit);
    (!rev.is_empty()).then(|| (url.to_owned(), rev.to_owned()))
}
