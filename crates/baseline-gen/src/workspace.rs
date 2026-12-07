use std::collections::BTreeMap;

pub struct Workspace {
    pub members: Vec<Member>,
    pub workspace_deps: BTreeMap<usize, WorkspaceDep>,
    pub dev: Profile,
    pub release: Profile,
    pub config: Config,
}

pub struct WorkspaceDep {
    pub default_features: bool,
    pub features: Vec<usize>,
}

pub struct Config {
    pub env: Vec<EnvVar>,
    pub rustflags: Rustflags,
    pub dev_rustflags: bool,
    pub release_rustflags: bool,
}

pub struct EnvVar {
    pub name: String,
    pub value: String,
    pub force: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Rustflags {
    None,
    Build,
    Target(Platform),
}

#[derive(Default)]
pub struct Profile {
    pub opt_level: Option<&'static str>,
    pub debug: Option<&'static str>,
    pub debug_assertions: Option<bool>,
    pub overflow_checks: Option<bool>,
    pub lto: Option<&'static str>,
    pub codegen_units: Option<u32>,
    pub strip: Option<&'static str>,
    pub packages: Vec<(Package, Override)>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Package {
    All,
    Member(usize),
}

#[derive(Default)]
pub struct Override {
    pub debug: Option<&'static str>,
    pub opt_level: Option<&'static str>,
    pub debug_assertions: Option<bool>,
    pub overflow_checks: Option<bool>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Lib {
    Rlib,
    Cdylib,
    ProcMacro,
}

pub struct Member {
    pub lib: Lib,
    pub features: usize,
    pub defaults: Vec<usize>,
    pub implies: Vec<(usize, usize)>,
    pub deps: Vec<Dep>,
    pub dev_deps: Vec<Dep>,
    pub build_deps: Vec<Dep>,
    pub build_script: bool,
    pub forwards: Vec<Forward>,
    pub bins: Vec<Bin>,
    pub integration_test: bool,
}

pub struct Bin {
    pub explicit: bool,
    pub required: Vec<usize>,
}

pub struct Dep {
    pub target: usize,
    pub enabled_by: Option<usize>,
    pub default_features: bool,
    pub features: Vec<usize>,
    pub platform: Platform,
    pub workspace: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Platform {
    Any,
    Unix,
    Linux,
    Windows,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum DepKind {
    Normal,
    Dev,
    Build,
}

pub struct Forward {
    pub feature: usize,
    pub kind: DepKind,
    pub dep: usize,
    pub dep_feature: usize,
}

pub enum Enable {
    Feature(String),
    Dep(usize),
    Forward {
        kind: DepKind,
        dep: usize,
        feature: usize,
    },
}

impl Platform {
    pub const fn active(self) -> bool {
        !matches!(self, Self::Windows)
    }

    pub const fn cfg(self) -> Option<&'static str> {
        match self {
            Self::Any => None,
            Self::Unix => Some("cfg(unix)"),
            Self::Linux => Some("cfg(target_os = \"linux\")"),
            Self::Windows => Some("cfg(windows)"),
        }
    }
}

impl Config {
    pub const fn rustflags_active(&self) -> bool {
        match self.rustflags {
            Rustflags::None => false,
            Rustflags::Build => true,
            Rustflags::Target(platform) => platform.active(),
        }
    }
}

impl Profile {
    fn member_override(&self, index: usize) -> Option<&Override> {
        self.packages
            .iter()
            .find(|(package, _)| *package == Package::Member(index))
            .map(|(_, settings)| settings)
    }

    pub fn debug_assertions(&self, index: usize, default: bool) -> bool {
        self.member_override(index)
            .and_then(|settings| settings.debug_assertions)
            .or(self.debug_assertions)
            .unwrap_or(default)
    }

    pub fn overflow_checks(&self, index: usize, default: bool) -> bool {
        self.member_override(index)
            .and_then(|settings| settings.overflow_checks)
            .or(self.overflow_checks)
            .unwrap_or(default)
    }

    pub fn opt_level(&self, index: usize, host: bool, default: &'static str) -> &'static str {
        let member = self
            .member_override(index)
            .and_then(|settings| settings.opt_level);
        if host {
            member.unwrap_or("0")
        } else {
            member.or(self.opt_level).unwrap_or(default)
        }
    }

    pub fn debug(&self, index: usize, default: bool) -> bool {
        let debug = self
            .member_override(index)
            .and_then(|settings| settings.debug)
            .or(self.debug);
        debug.map_or(default, |debug| {
            !matches!(debug, "false" | "0" | "\"none\"")
        })
    }
}

impl Member {
    pub fn deps_of(&self, kind: DepKind) -> &[Dep] {
        match kind {
            DepKind::Normal => &self.deps,
            DepKind::Dev => &self.dev_deps,
            DepKind::Build => &self.build_deps,
        }
    }

    pub fn feature_table(&self) -> Vec<(String, Vec<Enable>)> {
        if self.features == 0 {
            return Vec::new();
        }
        let mut table = vec![(
            "default".to_owned(),
            self.defaults
                .iter()
                .map(|feature| Enable::Feature(feature_name(*feature)))
                .collect(),
        )];
        for feature in 0..self.features {
            let mut enables = Vec::new();
            for (index, dep) in self.deps.iter().enumerate() {
                if dep.enabled_by == Some(feature) {
                    enables.push(Enable::Dep(index));
                }
            }
            for forward in &self.forwards {
                if forward.feature == feature {
                    enables.push(Enable::Forward {
                        kind: forward.kind,
                        dep: forward.dep,
                        feature: forward.dep_feature,
                    });
                }
            }
            for (from, to) in &self.implies {
                if *from == feature {
                    enables.push(Enable::Feature(feature_name(*to)));
                }
            }
            table.push((feature_name(feature), enables));
        }
        table
    }
}

pub fn feature_name(feature: usize) -> String {
    format!("f{feature}")
}
