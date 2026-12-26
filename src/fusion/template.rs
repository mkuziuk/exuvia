//! Pin the golden VMX and a unique named snapshot, then compare the evidence
//! recorded by template verification. No template mutation happens here.
use super::Fusion;
use crate::{Config, Error, Result, checked_path, env_or, pins, read_json, safe_relative};
use serde::Deserialize;
use serde_json::Value;
use std::path::{Path, PathBuf};

pub(super) struct Template {
    pub vmx: PathBuf,
    pub uid: String,
}

pub fn template_vmx(cfg: &Config) -> Result<PathBuf> {
    cfg.validate_state_root()?;
    let configured = env_or("EXUVIA_WINDOWS_TEMPLATE_VMX", "");
    let path = if configured.is_empty() {
        safe_relative(&cfg.state, pins::WINDOWS_TEMPLATE_RELATIVE_VMX)?
    } else {
        let invalid = || {
            Error::blocked(
                "EXUVIA_WINDOWS_TEMPLATE_VMX must name an absolute, non-symlink VMX path",
            )
        };
        let relative = configured.strip_prefix('/').ok_or_else(invalid)?;
        let path = safe_relative(Path::new("/"), relative).map_err(|_| invalid())?;
        if checked_path(&path)? != configured {
            return Err(invalid());
        }
        path
    };
    if path.extension().is_none_or(|ext| ext != "vmx") {
        return Err(Error::blocked("invalid Windows template VMX extension"));
    }
    Ok(path)
}

pub fn snapshot_name() -> Result<String> {
    let name = env_or(
        "EXUVIA_WINDOWS_FUSION_SNAPSHOT",
        pins::WINDOWS_TEMPLATE_SNAPSHOT,
    );
    if name.trim().is_empty() || name.contains(['\n', '\r']) || name.chars().count() > 80 {
        return Err(Error::blocked(
            "the configured Fusion snapshot name is unsafe",
        ));
    }
    Ok(name)
}

#[derive(Deserialize)]
struct Snapshot {
    #[serde(alias = "displayName")]
    name: String,
    #[serde(alias = "snapshotUID")]
    uid: Value,
}

pub(super) fn snapshot_uid(data: &[u8], name: &str) -> Result<String> {
    let invalid = || Error::blocked("the exact Windows template snapshot could not be resolved");
    let inventory = crate::json::parse(data)?;
    let snapshots: Vec<Snapshot> =
        crate::json::objects(&inventory["snapshots"]).ok_or_else(invalid)?;
    let mut matching = snapshots.iter().filter(|s| s.name == name);
    let entry = matching.next().ok_or_else(invalid)?;
    if matching.next().is_some() {
        return Err(invalid());
    }
    let id = |s: &Snapshot| {
        s.uid.as_u64().or_else(|| {
            s.uid
                .as_str()
                .filter(|v| v.bytes().all(|b| b.is_ascii_digit()))?
                .parse()
                .ok()
        })
    };
    let selected = id(entry).filter(|n| *n != 0).ok_or_else(invalid)?;
    if snapshots.iter().filter(|s| id(s) == Some(selected)).count() != 1 {
        return Err(invalid());
    }
    Ok(selected.to_string())
}

pub(super) fn verify(
    cfg: &Config,
    fusion: &Fusion<'_>,
    vmx: PathBuf,
    name: String,
) -> Result<Template> {
    if !vmx.is_file() {
        return Err(Error::blocked(
            "the configured Windows golden-template VMX is missing",
        ));
    }
    let manifest = cfg.state.join("template-manifest-windows.json");
    let manifest = PathBuf::from(env_or(
        "EXUVIA_WINDOWS_TEMPLATE_MANIFEST",
        checked_path(&manifest)?,
    ));
    if !manifest.symlink_metadata().is_ok_and(|m| m.is_file()) {
        return Err(Error::blocked(
            "Windows template has not passed verification",
        ));
    }
    let m = read_json(&manifest)?;
    let vmx_hash = super::probe::configuration_hash(&vmx)?;
    let provision_hash = super::probe::provision_hash(&cfg.home)?;
    let guest = &m["guest"];
    let proof = &guest["uiProof"];
    let nonempty = |value: &Value| value.as_str().is_some_and(|s| !s.trim().is_empty());
    // The installed Fusion build may change. The manifest still has to record
    // both provenance fields as well as a successful full-clone probe.
    if m["platform"] != "windows"
        || m["hypervisor"] != "fusion"
        || m["template"] != pins::WINDOWS_TEMPLATE_NAME
        || m["vmx"] != checked_path(&vmx)?
        || m["snapshot"] != name
        || m["clone_strategy"] != "full"
        || m["vmx_configuration_sha256"] != vmx_hash
        || !nonempty(&m["fusion_bundle_version"])
        || !nonempty(&m["fusion_build"])
        || m["vmcli_full_clone_probe"] != "passed"
        || m["vtpm"] != false
        || m["encrypted"] != false
        || m["iso"]["sha256"] != pins::WINDOWS_ISO_SHA256
        || m["winapp"]["version"] != pins::WINAPP_VERSION
        || m["winapp"]["sha256"] != pins::WINAPP_ARM64_SHA256
        || m["provision"]["schema"] != pins::WINDOWS_PROVISION_SCHEMA
        || m["provision"]["sha256"] != provision_hash
        || m["vision_proof"] != "passed"
        || guest["success"] != true
        || guest["architecture"] != "ARM64"
        || !nonempty(&guest["vmwareToolsVersion"])
        || guest["bridge"]["logonType"] != "InteractiveToken"
        || guest["bridge"]["localOnly"] != true
        || guest["bridge"]["oneShot"] != true
        || [
            "listWindows",
            "inspect",
            "click",
            "sendKeys",
            "markerObserved",
            "nonblank",
        ]
        .iter()
        .any(|key| proof[*key] != true)
    {
        return Err(Error::blocked(
            "Windows template verification manifest is stale or invalid",
        ));
    }
    let inventory = fusion.cli(&vmx, &["Snapshot", "query", "--format", "json"], None)?;
    let uid = snapshot_uid(&inventory, &name)?;
    if m["snapshot_uid"] != uid {
        return Err(Error::blocked(
            "the verified Windows template snapshot identity changed",
        ));
    }
    Ok(Template { vmx, uid })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_snapshot_requires_unique_name_and_uid() {
        let select = |entries: &str| {
            snapshot_uid(
                format!(r#"{{"snapshots":[{entries}]}}"#).as_bytes(),
                "clean",
            )
        };
        assert_eq!(select(r#"{"uid":42,"displayName":"clean"}"#).unwrap(), "42");
        assert!(snapshot_uid(br#"[[{"name":"clean","uid":42}]]"#, "clean").is_err());
        assert_eq!(
            select(r#"{"snapshotUID":"42","name":"clean"}"#).unwrap(),
            "42"
        );
        for bad in [
            "",
            r#"["clean",42]"#,
            r#"{"name":"clean","uid":42,"uid":42}"#,
            r#"{"name":"other","uid":42}"#,
            r#"{"name":"clean","uid":"-1"}"#,
            r#"{"name":"clean","uid":1.5}"#,
            r#"{"name":"clean","uid":1},{"name":"clean","uid":2}"#,
            r#"{"name":"clean","uid":1},{"name":"other","uid":"1"}"#,
            r#"{"name":"clean","uid":1,"snapshotUID":2}"#,
        ] {
            assert!(select(bad).is_err(), "{bad}");
        }
    }
}
