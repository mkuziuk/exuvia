use std::{fmt, str::FromStr};

use serde::{Deserialize, Serialize};

use crate::{Error, Result};

// Keep the CLI, state file and adapter spellings in one place. In particular
// "macos", "cleanup_failed" and "PASS_WITH_RETRY" are wire values.
macro_rules! string_enum {
    ($(#[$meta:meta])* $name:ident, $($(#[$attr:meta])* $variant:ident => $wire:literal),+ $(,)?) => {
        $(#[$meta])*
        #[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
        pub enum $name {
            $($(#[$attr])* #[serde(rename = $wire)] $variant),+
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
                String::deserialize(d)?.parse().map_err(serde::de::Error::custom)
            }
        }

        impl $name {
            pub const fn as_str(self) -> &'static str {
                match self { $(Self::$variant => $wire),+ }
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(self.as_str())
            }
        }

        impl FromStr for $name {
            type Err = Error;
            fn from_str(raw: &str) -> Result<Self> {
                match raw {
                    $($wire => Ok(Self::$variant),)+
                    _ => Err(Error::usage(concat!("expected one of: ", $($wire, " "),+))),
                }
            }
        }
    };
}

string_enum!(Platform, Macos => "macos", Linux => "linux", Windows => "windows");
string_enum!(Backend, Tart => "tart", Fusion => "fusion", Kvm => "kvm");
string_enum!(RemoteShell, Posix => "posix", WindowsPowerShell => "powershell.exe", PowerShell => "pwsh.exe");
string_enum!(#[derive(Default)] Status,
    #[default] Created => "created", Starting => "starting", Running => "running", Stopping => "stopping",
    Blocked => "blocked", CleanupFailed => "cleanup_failed", Deleted => "deleted", Kept => "kept",
);
string_enum!(Outcome,
    Pass => "PASS", PassWithRetry => "PASS_WITH_RETRY", Fail => "FAIL",
    Blocked => "BLOCKED", Skipped => "SKIPPED",
);
string_enum!(CredentialCleanup, Safe => "safe", Unsafe => "unsafe", Unconfirmed => "unconfirmed");

impl Platform {
    pub fn default_shell(self) -> RemoteShell {
        match self {
            Self::Windows => RemoteShell::WindowsPowerShell,
            Self::Macos | Self::Linux => RemoteShell::Posix,
        }
    }

    pub fn local_backend(self) -> Backend {
        match self {
            Self::Windows => Backend::Fusion,
            Self::Macos | Self::Linux => Backend::Tart,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub platform: Platform,
    pub backend: Backend,
    pub host: String,
    pub architecture: &'static str,
}

impl Target {
    /// A missing execution host is local for older records. A remote host
    /// always requires the explicit KVM protocol, including during teardown.
    pub fn validated(platform: Platform, backend: Backend, host: String) -> Result<Self> {
        let architecture = match (platform, backend, host.as_str()) {
            (Platform::Macos, Backend::Tart, "local")
            | (Platform::Windows, Backend::Fusion, "local") => "arm64",
            (Platform::Linux, Backend::Tart, "local") => "aarch64",
            (Platform::Windows | Platform::Linux, Backend::Kvm, remote)
                if remote != "local" && crate::safe_name(remote, 128) =>
            {
                "x86_64"
            }
            _ => {
                return Err(Error::blocked(
                    "incompatible platform, hypervisor or execution host",
                ));
            }
        };
        Ok(Self {
            platform,
            backend,
            host,
            architecture,
        })
    }

    pub fn check_translation(&self, requested: bool) -> Result<()> {
        if requested && (self.platform != Platform::Linux || self.backend != Backend::Tart) {
            return Err(Error::blocked("--linux-x64 requires local Linux on Tart"));
        }
        Ok(())
    }
}

#[derive(Debug, Eq, PartialEq)]
pub struct Identity {
    pub vm: String,
    pub label: String,
}

pub fn identity(platform: Platform, id: &str) -> Identity {
    if platform == Platform::Windows {
        Identity {
            vm: format!("maclab-run-windows-{id}"),
            label: String::new(),
        }
    } else {
        Identity {
            vm: format!("maclab2-run-{platform}-{id}"),
            label: format!("com.maclab.run.{platform}.{id}"),
        }
    }
}
