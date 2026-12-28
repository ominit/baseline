use std::env;
use std::fs;
use std::io;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::PathBuf;
use std::process::Command;

use tempfile::TempDir;

use super::invalid;

pub(super) fn isolated() -> io::Result<Option<TempDir>> {
    let Some(home) = env::var_os("CARGO_HOME")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::home_dir().map(|path| path.join(".cargo")))
    else {
        return Ok(None);
    };
    let home = std::path::absolute(home)?;
    if !home.join("config").try_exists()? && !home.join("config.toml").try_exists()? {
        return Ok(None);
    }

    let parent = home
        .parent()
        .ok_or_else(|| invalid("invalid Cargo home".to_owned()))?;
    let temp = tempfile::Builder::new()
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(parent)?;
    let config = Command::new("cargo")
        .current_dir(temp.path())
        .env("CARGO_HOME", &home)
        .env("RUSTC_BOOTSTRAP", "1")
        .args(["-Z", "unstable-options", "config", "get", "--format=json"])
        .output()?;
    if !config.status.success() {
        return Err(invalid("cannot read Cargo home configuration".to_owned()));
    }
    let mut table: toml::Table = serde_json::from_slice(&config.stdout)?;
    table.retain(|key, _| {
        matches!(
            key,
            "source" | "registries" | "registry" | "credential-alias" | "http" | "net" | "cache"
        )
    });
    fs::write(temp.path().join("config.toml"), table.to_string())?;
    for dir in ["git", "registry"] {
        fs::create_dir_all(home.join(dir))?;
        symlink(home.join(dir), temp.path().join(dir))?;
    }
    for file in [
        "credentials",
        "credentials.toml",
        ".package-cache",
        ".package-cache-mutate",
        ".global-cache",
    ] {
        symlink(home.join(file), temp.path().join(file))?;
    }
    Ok(Some(temp))
}
