use std::{
    env, fs, io,
    path::{Path, PathBuf},
};

use serde::Deserialize;

use crate::{Backend, Error, Platform, Result, Target, checked_path, read_json, safe_relative};

#[derive(Clone, Debug)]
pub struct Config {
    pub home: PathBuf,
    pub state: PathBuf,
    pub state_input: PathBuf,
    pub results: PathBuf,
    pub ssh_user: String,
    pub ssh_key: PathBuf,
    pub known_hosts: PathBuf,
    pub ssh_bin: String,
    pub scp_bin: String,
    pub launchctl: String,
    pub security: String,
    pub peekaboo: String,
    pub bridge: String,
}

pub fn env_or(name: &str, fallback: &str) -> String {
    env::var(name)
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback.to_owned())
}

fn path_or(name: &str, fallback: PathBuf) -> PathBuf {
    env::var_os(name)
        .filter(|s| !s.is_empty())
        .map_or(fallback, PathBuf::from)
}

fn timeout(name: &str, default: u64) -> Result<u64> {
    env_or(name, &default.to_string())
        .parse()
        .ok()
        .filter(|s| {
            *s > 0
                && std::time::Instant::now()
                    .checked_add(std::time::Duration::from_secs(*s))
                    .is_some()
        })
        .ok_or_else(|| Error::usage(format!("{name} must be a positive number of seconds")))
}

pub fn checkout() -> Result<PathBuf> {
    if let Some(home) = env::var_os("MACLAB_HOME").filter(|p| !p.is_empty()) {
        return Ok(fs::canonicalize(home)?);
    }
    let exe = env::current_exe()?;
    exe.ancestors()
        .skip(1)
        .find(|p| p.join("bin/exuvia").is_file() && p.join("config/pins.zsh").is_file())
        .map(Path::to_owned)
        .ok_or_else(|| Error::blocked("cannot locate the Exuvia checkout. Set MACLAB_HOME"))
}

/// Template tools read the pins from disk. Refuse to start work with a
/// controller built for a different set, without gating recovery on a build.
pub fn check_pins(home: &Path) -> Result<()> {
    if fs::read(home.join("config/pins.zsh"))? != include_bytes!("../config/pins.zsh") {
        return Err(Error::blocked(
            "controller pins changed. Rebuild with cargo build --locked --release --target-dir target",
        ));
    }
    Ok(())
}

/// The checkout launcher and template tools share this selection. Resolve it
/// here as well when the compiled binary is invoked directly.
pub fn state_dir(home: &Path) -> Result<PathBuf> {
    if let Some(path) = env::var_os("MACLAB_STATE_DIR").filter(|p| !p.is_empty()) {
        return Ok(path.into());
    }
    let file = home.join("config/state-dir.local");
    match file.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(home.join(".state")),
        Ok(m) if m.is_file() => {}
        _ => {
            return Err(Error::blocked(
                "config/state-dir.local must be a readable regular file",
            ));
        }
    }
    let text = fs::read_to_string(&file)?;
    let path = PathBuf::from(text.trim_end_matches('\n'));
    if !path.is_absolute()
        || path.parent().is_none()
        || !path.is_dir()
        || path.canonicalize()?.as_os_str() != path.as_os_str()
    {
        return Err(Error::blocked(
            "config/state-dir.local must name an existing absolute, non-symlink state directory",
        ));
    }
    checked_path(&path)?;
    Ok(path)
}

impl Config {
    #[cfg(not(feature = "ci-fixtures"))]
    pub fn supports_local_host(&self, _backend: Backend) -> bool {
        cfg!(all(target_os = "macos", target_arch = "aarch64"))
    }

    // Intel CI exercises the same lifecycle with the suite's explicit fake
    // programs. Reject the normal host configuration even on Apple silicon.
    #[cfg(feature = "ci-fixtures")]
    pub fn supports_local_host(&self, backend: Backend) -> bool {
        let Some(root) = env::var_os("MOCK_MACLAB_ROOT").map(PathBuf::from) else {
            return false;
        };
        let Some(sandbox) = root.parent() else {
            return false;
        };
        if !cfg!(target_os = "macos")
            || !root.is_dir()
            || !root.ends_with("mock")
            || self.state_input != sandbox.join("state")
        {
            return false;
        }
        let mocks = self.home.join("tests/mocks");
        let tools = match backend {
            Backend::Tart => ["MACLAB_TART_BIN", "MACLAB_LAUNCHCTL_BIN"],
            Backend::Fusion => ["MACLAB_VMCLI_BIN", "MACLAB_VMRUN_BIN"],
            Backend::Kvm => return false,
        };
        // The failure-injection wrappers live beside the mock state.
        tools
            .into_iter()
            .chain(["MACLAB_SSH_BIN", "MACLAB_SCP_BIN", "MACLAB_SECURITY_BIN"])
            .all(|key| {
                let Some(path) = env::var_os(key).map(PathBuf::from) else {
                    return false;
                };
                (path.parent() == Some(&mocks) || path.parent() == Some(sandbox))
                    && path.symlink_metadata().is_ok_and(|meta| meta.is_file())
            })
    }

    // Resolve only the deadlines an operation needs. A bad UI or readiness
    // setting must never prevent status, recovery or a different adapter.
    pub fn vm_timeout(&self) -> Result<u64> {
        timeout("MACLAB_VM_TIMEOUT_SECONDS", 300)
    }

    pub fn ssh_timeout(&self) -> Result<u64> {
        timeout("MACLAB_SSH_TIMEOUT_SECONDS", 300)
    }

    pub fn session_timeout(&self) -> Result<u64> {
        timeout("MACLAB_SESSION_TIMEOUT_SECONDS", 180)
    }

    pub fn bridge_timeout(&self) -> Result<u64> {
        timeout("MACLAB_BRIDGE_TIMEOUT_SECONDS", 60)
    }

    pub fn ui_timeout(&self) -> Result<u64> {
        timeout("MACLAB_UI_TIMEOUT_SECONDS", 15)
    }

    pub fn ssh_public_key(&self) -> PathBuf {
        let mut path = self.ssh_key.as_os_str().to_os_string();
        path.push(".pub");
        path.into()
    }

    pub fn require_keys(&self) -> Result<()> {
        if !self.ssh_key.is_file() || !self.ssh_public_key().is_file() {
            return Err(Error::blocked(
                "dedicated SSH key is missing; run bin/bootstrap-host",
            ));
        }
        Ok(())
    }

    pub fn load(home: PathBuf, state_input: PathBuf) -> Result<Self> {
        let state = match state_input.canonicalize() {
            Ok(dir) => dir,
            Err(e) if e.kind() == io::ErrorKind::NotFound => std::path::absolute(&state_input)?,
            Err(e) => return Err(e.into()),
        };
        checked_path(&state)?;
        let config_dir = path_or(
            "MACLAB_CONFIG_DIR",
            PathBuf::from(env::var_os("HOME").ok_or_else(|| Error::blocked("HOME is unset"))?)
                .join(".config/maclab"),
        );
        let ssh_user = env_or("MACLAB_SSH_USER", "admin");
        Ok(Self {
            state,
            state_input,
            results: path_or("MACLAB_RESULTS_DIR", home.join("results")),
            ssh_bin: env_or("MACLAB_SSH_BIN", "/usr/bin/ssh"),
            scp_bin: env_or("MACLAB_SCP_BIN", "/usr/bin/scp"),
            launchctl: env_or("MACLAB_LAUNCHCTL_BIN", "/bin/launchctl"),
            security: env_or("MACLAB_SECURITY_BIN", "/usr/bin/security"),
            ssh_key: path_or("MACLAB_SSH_KEY", config_dir.join("id_ed25519")),
            known_hosts: path_or("MACLAB_KNOWN_HOSTS", config_dir.join("known_hosts")),
            peekaboo: env_or("MACLAB_REMOTE_PEEKABOO", "/usr/local/bin/peekaboo"),
            bridge: env_or(
                "MACLAB_REMOTE_BRIDGE",
                &format!("/Users/{ssh_user}/Library/Application Support/Peekaboo/bridge.sock"),
            ),
            ssh_user,
            home,
        })
    }

    /// Check the *original* path as well as the resolved path. The stable
    /// system spellings /tmp and /var on macOS point into /private.
    pub fn validate_state_root(&self) -> Result<()> {
        let raw = &self.state_input;
        if !raw.is_absolute() || raw.parent().is_none() {
            return Err(Error::blocked(
                "expected an absolute, non-root Windows state directory",
            ));
        }
        let base = ["/tmp", "/var"]
            .into_iter()
            .map(Path::new)
            .find(|p| cfg!(target_os = "macos") && raw.starts_with(p) && raw != p)
            .unwrap_or(Path::new("/"));
        let relative = checked_path(raw.strip_prefix(base).expect("absolute state path"))?;
        safe_relative(base, relative).map_err(|_| Error::blocked("unsafe Windows state root"))?;
        Ok(())
    }

    /// Only creation needs a writable results root. In-flight runs use their
    /// persisted directories even if this checkout's defaults have changed.
    pub fn prepare(&mut self) -> Result<()> {
        let runs = safe_relative(&self.state, "runs")?;
        fs::create_dir_all(runs)?;
        self.state = self.state.canonicalize()?;
        fs::create_dir_all(&self.results)?;
        self.results = self.results.canonicalize()?;
        checked_path(&self.results)?;
        Ok(())
    }

    pub fn target(&self, platform: Platform) -> Result<Target> {
        #[derive(Deserialize)]
        struct Entry {
            host: String,
            hypervisor: Backend,
            architecture: String,
        }
        let file = path_or("MACLAB_TARGETS_FILE", self.home.join("config/targets.json"));
        let invalid = || {
            Error::blocked(format!(
                "missing or invalid {platform} execution target in {}",
                file.display()
            ))
        };
        let mut map = read_json(&file)?;
        let entry: Entry =
            serde_json::from_value(map.get_mut(platform.as_str()).ok_or_else(invalid)?.take())
                .map_err(|_| invalid())?;
        let target = Target::validated(platform, entry.hypervisor, entry.host)?;
        if entry.architecture != target.architecture {
            return Err(invalid());
        }
        Ok(target)
    }
}
