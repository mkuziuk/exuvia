//! Read-only Fusion proofs shared by the controller and the template builder.
//! These probes never modify a VM or select a run target.

mod lease;

use crate::{Error, Result, pins, safe_relative, sha256, sha256_file};
use clap::Subcommand;
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read, Write},
    net::Ipv4Addr,
    path::{Path, PathBuf},
};

#[derive(Subcommand)]
pub enum Probe {
    ProvisionHash,
    PowerState {
        vmx: PathBuf,
    },
    VmxProcesses {
        app: PathBuf,
        vmx: PathBuf,
    },
    VmxHash {
        vmx: PathBuf,
    },
    Identity {
        vmx: PathBuf,
    },
    Lease {
        mac: String,
        started: u64,
    },
    Address {
        vmx: PathBuf,
        template: PathBuf,
        started: u64,
    },
    SnapshotUid {
        name: String,
    },
}

impl Probe {
    pub fn execute(self, home: &Path) -> Result<()> {
        let value = match self {
            Self::ProvisionHash => {
                crate::config::check_pins(home)?;
                provision_hash(home)?
            }
            Self::PowerState { vmx } => {
                let config = crate::Config::load(home.to_owned(), crate::config::state_dir(home)?)?;
                super::ownership::query_power(&config, &vmx)?.to_owned()
            }
            Self::VmxProcesses { app, vmx } => {
                let mut listing = Vec::new();
                io::stdin().read_to_end(&mut listing)?;
                for pid in super::process::vmx_pids(&listing, &app, &vmx)? {
                    writeln!(io::stdout(), "{pid}")?;
                }
                return Ok(());
            }
            Self::VmxHash { vmx } => configuration_hash(&vmx)?,
            Self::Identity { vmx } => {
                let (mac, uuid) = identity(&vmx)?;
                format!("{mac}\t{uuid}")
            }
            Self::Lease { mac, started } => lease::lookup(&mac, started)?.to_string(),
            Self::Address {
                vmx,
                template,
                started,
            } => address(&vmx, &template, started)?.to_string(),
            Self::SnapshotUid { name } => {
                super::template::snapshot_uid(io::read_to_string(io::stdin())?.as_bytes(), &name)?
            }
        };
        Ok(writeln!(io::stdout(), "{value}")?)
    }
}

/// Preserve the byte-for-byte manifest contract across checkout locations.
/// Runtime helpers are verified after upload and never enter this digest.
pub(super) fn provision_hash(home: &Path) -> Result<String> {
    let mut payload = String::new();
    for relative in [
        "libexec/template/windows/prepare-guest.ps1",
        "libexec/template/windows/verify-template.ps1",
        "libexec/guest/windows/provision-template.ps1",
    ] {
        let path = safe_relative(home, relative)?;
        if !path.is_file() {
            return Err(Error::blocked(format!(
                "missing Windows provisioner {relative}"
            )));
        }
        let name = relative.rsplit('/').next().unwrap();
        payload.push_str(&format!("{name} {}\n", sha256_file(&path)?));
    }
    payload.push_str(&format!(
        "winapp {} {}\n",
        pins::WINAPP_VERSION,
        pins::WINAPP_ARM64_SHA256
    ));
    Ok(sha256(payload.as_bytes()))
}

fn regular_text(path: &Path) -> Result<String> {
    if !path.symlink_metadata()?.is_file() {
        return Err(Error::blocked(format!(
            "expected a regular file: {}",
            path.display()
        )));
    }
    Ok(fs::read_to_string(path)?)
}

// Parse only the settings involved in this proof. A VMX may contain other,
// unrelated settings, including repeated generated values.
fn fields<'a>(text: &'a str, wanted: &[&str]) -> Result<BTreeMap<&'a str, &'a str>> {
    let mut fields = BTreeMap::new();
    for line in text.lines() {
        let Some((key, raw)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        if !wanted.contains(&key) {
            continue;
        }
        let value = raw
            .trim()
            .strip_prefix('"')
            .and_then(|v| v.strip_suffix('"'))
            .filter(|v| !v.contains(['"', '\r', '\0']))
            .ok_or_else(|| Error::blocked(format!("invalid VMX setting {key}")))?;
        if fields.insert(key, value).is_some() {
            return Err(Error::blocked(format!("duplicate VMX setting {key}")));
        }
    }
    Ok(fields)
}

pub(super) fn configuration_hash(vmx: &Path) -> Result<String> {
    const KEYS: &[&str] = &[
        "config.version",
        "virtualHW.version",
        "displayName",
        "firmware",
        "guestOS",
        "tools.syncTime",
        "numvcpus",
        "memsize",
        "nvme0:0.fileName",
        "nvme0:0.present",
        "ethernet0.connectionType",
        "ethernet0.addressType",
        "ethernet0.virtualDev",
        "ethernet0.present",
    ];
    let text = regular_text(vmx)?;
    let fields = fields(&text, KEYS)?;
    if fields.len() != KEYS.len() {
        return Err(Error::blocked("incomplete Windows VMX configuration"));
    }
    let mut payload = String::new();
    for (key, value) in fields {
        payload.push_str(&format!("{key}={value}\n"));
    }
    Ok(sha256(payload.as_bytes()))
}

fn mac_valid(mac: &str) -> bool {
    mac.len() == 17
        && mac
            .split(':')
            .all(|octet| octet.len() == 2 && octet.bytes().all(|c| c.is_ascii_hexdigit()))
}

fn identity(vmx: &Path) -> Result<(String, String)> {
    let text = regular_text(vmx)?;
    let fields = fields(
        &text,
        &[
            "ethernet0.present",
            "ethernet0.connectionType",
            "ethernet0.addressType",
            "ethernet0.generatedAddress",
            "ethernet0.address",
            "uuid.bios",
        ],
    )?;
    let get = |key| {
        fields
            .get(key)
            .copied()
            .unwrap_or_default()
            .to_ascii_lowercase()
    };
    let mac = match get("ethernet0.addressType").as_str() {
        "generated" => get("ethernet0.generatedAddress"),
        "static" | "manual" => get("ethernet0.address"),
        _ => {
            return Err(Error::blocked(
                "unsupported Windows VMX network address type",
            ));
        }
    };
    let uuid = get("uuid.bios").replace([' ', '-'], "");
    if get("ethernet0.present") != "true"
        || get("ethernet0.connectionType") != "nat"
        || !mac_valid(&mac)
        || uuid.len() != 32
        || !uuid.bytes().all(|c| c.is_ascii_hexdigit())
    {
        return Err(Error::blocked("invalid Windows VMX identity"));
    }
    Ok((mac, uuid))
}

pub(super) fn address(vmx: &Path, template: &Path, started: u64) -> Result<Ipv4Addr> {
    let (mac, uuid) = identity(vmx)?;
    let (golden_mac, golden_uuid) = identity(template)?;
    if mac == golden_mac || uuid == golden_uuid {
        return Err(Error::blocked("Windows clone reused the template identity"));
    }
    lease::lookup(&mac, started)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vmx_requires_one_quoted_value_per_setting() {
        for text in ["a = 1", "a = \"x\"\na = \"x\"", "a = \"x\" # \"y\""] {
            assert!(fields(text, &["a"]).is_err());
        }
        let map = fields("b = \"a b\"\r\nignore = 2\na=\"x\"", &["a", "b"]).unwrap();
        assert_eq!(
            map.into_iter().collect::<Vec<_>>(),
            [("a", "x"), ("b", "a b")]
        );
    }

    #[test]
    fn identity_handles_only_exact_nat_addresses_and_bios_ids() {
        let valid = "ethernet0.present = \"TRUE\"\nethernet0.connectionType=\"nat\"\n\
                     ethernet0.addressType=\"manual\"\nethernet0.address=\"00:50:56:AA:BB:01\"\n\
                     uuid.bios=\"11 11 11 11 11 11 11 11-11 11 11 11 11 11 11 11\"";
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("test.vmx");
        fs::write(&path, valid).unwrap();
        assert_eq!(
            identity(&path).unwrap(),
            ("00:50:56:aa:bb:01".to_string(), "1".repeat(32))
        );
        for (from, to) in [
            ("nat", "bridged"),
            ("manual", "generated"),
            ("BB", "ZZ"),
            ("11-11", "111"),
        ] {
            fs::write(&path, valid.replace(from, to)).unwrap();
            assert!(identity(&path).is_err());
        }
    }
}
