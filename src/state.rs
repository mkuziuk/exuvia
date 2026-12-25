//! The state file is a flat, versioned object shared with the recorder and
//! launcher. Only the controller owns lifecycle transitions and receipts.
mod credentials;
use crate::model::{CredentialCleanup, RemoteShell};
use credentials::CredentialUse;

use crate::{Backend, Error, Outcome, Platform, Result, Status, Target, checked_path};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::path::PathBuf;

pub const SCHEMA: u8 = 1;

/// A guarded command may recover a damaged record at claim time only.
/// Once restricted to ownership, no later write can re-enable guest access.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Access {
    Normal,
    Guarded,
    Cleanup,
    OwnershipOnly,
}

// Missing and null have different meanings. An absent route may have an old
// local default, but an explicitly invalid one must never select an adapter.
fn present<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

fn zero(n: &u64) -> bool {
    *n == 0
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PendingInstall {
    pub started_at: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub installer_exited: bool,
}

// The flat format distinguishes missing fields from explicit null. Name the
// adapter alongside its proofs so recovery can set unrelated data aside.
macro_rules! run_state {
    (ownership { $($key:ident: $ty:ty $(=> $backend:ident)?,)* } observations { $($obs:ident: $kind:ty,)* }) => {
        #[derive(Debug, Default, Serialize, Deserialize)]
        pub struct RunState {
            pub state_schema: u8,
            pub recovery_only: bool,
            pub run_id: String,
            pub status: Status,
            pub result_dir: PathBuf,
            // A missing or malformed stamp cannot identify any directory.
            #[serde(default)]
            pub result_directory: Option<DirectoryId>,
            pub vm_name: String,
            $(
                #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
                pub $key: Option<$ty>,
            )*
            $(
                #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
                pub $obs: Option<$kind>,
            )*
            #[serde(default, skip_serializing_if = "std::ops::Not::not")]
            pub app_launched: bool,
            #[serde(default, skip_serializing_if = "zero")]
            pub ui_failure_evidence_count: u64,
            // Future fields and uninterpreted evidence survive state changes.
            #[serde(flatten)]
            pub extra: Map<String, Value>,
        }

        const PROOFS: &[(Backend, &str)] = &[
            $($( (Backend::$backend, stringify!($key)), )?)*
        ];
        const OBSERVATIONS: &[&str] = &[
            $(stringify!($obs),)* "app_launched", "ui_failure_evidence_count",
        ];
    };
}

run_state! {
    ownership {
        identity_schema: u8,
        platform: Platform,
        hypervisor: Backend,
        execution_host: String,
        linux_x64: bool,
        launch_label: String,
        start_requested_at: String,
        vm_start_at: String,
        ready_at: String,
        blocked_reason: String,

        tart_clone_confirmed: bool => Tart,
        tart_delete_pending: bool => Tart,
        vm_dir: String => Fusion,
        vmx_path: String => Fusion,
        fusion_directory: DirectoryId => Fusion,
        fusion_delete_directory: DirectoryId => Fusion,
        clone_type: String => Fusion,
        runner_protocol: u8 => Kvm,
        runner_owner: String => Kvm,
        runner_start_fence_required: bool => Kvm,
    }
    observations {
        video: crate::video::Video,
        started_at: String,
        expected_architecture: String,
        ssh_user: String,
        ssh_authentication: String,
        known_hosts: String,
        remote_shell: RemoteShell,
        template_name: String,
        template_manifest: String,
        template_vmx: String,
        fusion_snapshot: String,
        runner_template_sha256: String,
        runner_lease_seconds: u64,
        runner_lease_at: u64,
        repo: String,
        repo_slug: String,
        origin: String,
        revision: String,
        dirty: bool,
        secret_scope: String,
        secret_bearing: bool,
        secret_uses: Vec<CredentialUse>,
        secret_pending_fields: Vec<String>,
        secret_cleanup: CredentialCleanup,
        secret_field_cleared_at: String,
        secret_failure: String,

        ip: std::net::IpAddr,
        desktop_uid: u64,
        guest_version: String,
        architecture: String,
        guest_session: String,
        guest_build: String,
        guest_update_level: String,
        guest_tools_version: String,
        ui_driver: String,
        ui_driver_version: String,
        windows_runtime_helpers: Vec<crate::windows::Helper>,
        windows_hwnd: Option<String>,
        windows_window_title: Option<String>,
        windows_app: Option<String>,

        app_start_requested_at: String,
        app_start_completed_at: String,
        install_pending: PendingInstall,
        install_start_at: String,
        installed_at: String,
        installed_app: String,
        artifact: String,
        artifact_sha256: String,
        artifact_transferred_sha256: String,
        artifact_architecture: String,
        artifact_type: String,
        x64_emulated_smoke: bool,
        app_launched_at: String,
        launched_app: String,
        secure_snapshot_sha256: String,
        // Missing before launch, null when retired, otherwise a confirmed token.
        launch_token: Option<String>,
        collect_start_at: String,
        collected_at: String,
        finished_at: String,
        outcome: Outcome,
        reported_at: String,
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirectoryId {
    pub dev: String,
    pub ino: String,
}

impl RunState {
    // Serde also accepts positional arrays for structs. These receipts are
    // named objects on disk, never tuples in declaration order.
    fn from_record(record: &Value) -> Option<Self> {
        for key in [
            "result_directory",
            "fusion_directory",
            "fusion_delete_directory",
            "install_pending",
        ] {
            if record.get(key).is_some_and(Value::is_array) {
                return None;
            }
        }
        let state: Self = crate::json::object(record)?;
        match (state.platform, state.remote_shell) {
            (_, None)
            | (
                Some(Platform::Windows),
                Some(RemoteShell::WindowsPowerShell | RemoteShell::PowerShell),
            )
            | (None | Some(Platform::Macos | Platform::Linux), Some(RemoteShell::Posix)) => {
                Some(state)
            }
            _ => None,
        }
    }

    /// Called only with the run directory locked for explicit deletion.
    /// Both old controllers used VM identity schema 2. Neither recorded a
    /// state version. Never promote a run based on guesses about its writer.
    pub fn migrate(record: &mut Value, id: &str) -> Result<bool> {
        let fields = record
            .as_object_mut()
            .ok_or_else(|| Error::blocked("expected a run record"))?;
        if fields.contains_key("state_schema") {
            return Ok(false);
        }
        if fields.get("identity_schema") != Some(&json!(2)) {
            fields.entry("run_id").or_insert_with(|| json!(id));
            fields
                .entry("status")
                .or_insert_with(|| json!(Status::Blocked));
        }
        fields.insert("state_schema".into(), json!(SCHEMA));
        fields.insert("recovery_only".into(), json!(true));
        Ok(true)
    }

    fn ownership_only(mut record: Value) -> Result<Self> {
        let fields = record
            .as_object_mut()
            .ok_or_else(|| Error::blocked("expected a run record"))?;
        // Only a missing hypervisor permits the old local default. Routing
        // fields remain in the record and still undergo full target checks.
        let backend = match fields.get("hypervisor") {
            Some(value) => Backend::deserialize(value),
            None => fields.get("platform").map_or(Ok(Backend::Tart), |p| {
                Platform::deserialize(p).map(Platform::local_backend)
            }),
        }
        .map_err(|_| Error::blocked("invalid recorded route"))?;
        // A missing or malformed stamp can never authorize evidence I/O.
        if fields
            .get("result_directory")
            .is_some_and(|id| crate::json::object::<DirectoryId>(id).is_none())
        {
            fields.remove("result_directory");
        }
        // Only a shell clone can use a start time as ownership evidence.
        // The reason for a failed clone can veto that proof. Fusion also
        // checks it when an explicit clone type was recorded.
        let legacy = fields.get("recovery_only") == Some(&Value::Bool(true))
            && !fields.contains_key("start_requested_at")
            && match backend {
                Backend::Tart => !fields.contains_key("tart_clone_confirmed"),
                Backend::Fusion => !fields.contains_key("clone_type"),
                Backend::Kvm => false,
            };
        let mut opaque = Map::new();
        // A confirmed versioned clone has its own ownership proof. The
        // preflight marker must still veto any legacy timestamp fallback.
        if fields.get("recovery_only") == Some(&Value::Bool(false))
            && fields.get("status") != Some(&json!(Status::Created))
            && let Some(start) = fields.remove("start_requested_at")
        {
            opaque.insert("start_requested_at".into(), start);
        }
        if !legacy {
            for key in ["vm_start_at", "ready_at", "blocked_reason"] {
                if key == "blocked_reason" && backend == Backend::Fusion {
                    continue;
                }
                if let Some(value) = fields.remove(key) {
                    opaque.insert(key.into(), value);
                }
            }
        }
        let other_proofs = PROOFS
            .iter()
            .filter_map(|&(adapter, key)| (backend != adapter).then_some(key));
        for key in OBSERVATIONS.iter().copied().chain(other_proofs) {
            if let Some(value) = fields.remove(key) {
                opaque.insert(key.into(), value);
            }
        }
        let mut state = Self::from_record(&record)
            .ok_or_else(|| Error::blocked("invalid recorded ownership"))?;
        state.extra.extend(opaque);
        // Deletion replaces finished_at and a guarded finish replaces outcome.
        // Repairing either field must not make a later rerender eligible to pass.
        if !state.recovery_only
            && state.blocked_reason.is_none()
            && !state.extra.contains_key("blocked_reason")
        {
            state.blocked_reason =
                Some("Damaged run state required ownership-only cleanup.".into());
        }
        Ok(state)
    }

    pub fn decode(record: Value, id: &str, access: Access) -> Result<(Self, Access)> {
        if record.get("state_schema").is_none() {
            return Err(Error::blocked(
                "unversioned run. Use status or cleanup, then start a new run",
            ));
        }
        // A healthy guest can still shut down over its pinned SSH connection.
        // Damaged receipts and pre-migration records authorize only the
        // hypervisor's own teardown, with the original observations preserved.
        let migrated = record.get("recovery_only") == Some(&Value::Bool(true));
        if migrated && matches!(access, Access::Normal | Access::Guarded) {
            return Err(Error::blocked(
                "migrated runs allow status and cleanup only",
            ));
        }
        // A well-formed earlier Rust record can carry a saved or active
        // recording. Keep its credential policy for the local video worker.
        // The recovery_only flag still disables all SSH access.
        let complete = if access == Access::OwnershipOnly {
            None
        } else {
            Self::from_record(&record)
                .filter(|s| !migrated || (s.video.is_some() && s.secret_bearing().is_ok()))
        };
        let (state, next) = match complete {
            Some(state) if access == Access::Guarded => (state, Access::Normal),
            Some(state) => (state, access),
            None if access == Access::Normal => {
                return Err(Error::blocked("invalid recorded run state"));
            }
            None => (Self::ownership_only(record)?, Access::OwnershipOnly),
        };
        if state.state_schema != SCHEMA {
            return Err(Error::blocked("unsupported run state version"));
        }
        if state.run_id != id {
            return Err(Error::blocked(
                "recorded run ID does not match the requested ID",
            ));
        }
        let result = &state.result_dir;
        if !result.is_absolute()
            || result.parent().is_none()
            || (state.identity_schema == Some(2)
                && result.file_name().and_then(|s| s.to_str()) != Some(id))
        {
            return Err(Error::blocked("invalid recorded result directory"));
        }
        checked_path(result)?;
        Ok((state, next))
    }

    pub fn checked_target(&self) -> Result<Target> {
        let target = self.target()?;
        if self.expected_architecture.as_deref() != Some(target.architecture) {
            return Err(Error::blocked("unexpected recorded guest architecture"));
        }
        Ok(target)
    }

    pub fn target(&self) -> Result<Target> {
        let platform = self.platform.unwrap_or(Platform::Macos);
        let target = Target::validated(
            platform,
            self.hypervisor.unwrap_or_else(|| platform.local_backend()),
            self.execution_host
                .clone()
                .unwrap_or_else(|| "local".into()),
        )?;
        target.check_translation(self.linux_x64.unwrap_or_default())?;
        Ok(target)
    }

    #[cfg(test)]
    pub fn for_test() -> Self {
        Self {
            state_schema: SCHEMA,
            identity_schema: Some(2),
            run_id: "fixture".into(),
            secret_bearing: Some(false),
            secret_uses: Some(Vec::new()),
            platform: Some(Platform::Macos),
            vm_name: "maclab2-run-macos-fixture".into(),
            launch_label: Some("com.maclab.run.macos.fixture".into()),
            result_dir: "/tmp/results/fixture".into(),
            ..Self::default()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_endpoints_never_authorize_guest_access() {
        let mut raw = json!(RunState::for_test());
        for (key, value) in [
            ("ip", json!("localhost")),
            ("ip", json!("192.0.2.1:22")),
            ("ip", json!({"V4":[192,0,2,1]})),
            ("remote_shell", json!("powershell.exe")),
            ("remote_shell", json!("unknown")),
        ] {
            raw[key] = value.clone();
            assert!(RunState::decode(raw.clone(), "fixture", Access::Normal).is_err());
            let (recovered, access) =
                RunState::decode(raw.clone(), "fixture", Access::Cleanup).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert_eq!(recovered.extra[key], value);
            raw.as_object_mut().unwrap().remove(key);
        }
    }

    #[test]
    fn receipts_require_named_fields_even_when_every_value_is_valid() {
        for (key, value) in [
            ("result_directory", json!(["12", "345"])),
            ("fusion_directory", json!(["12", "345"])),
            ("fusion_delete_directory", json!(["12", "345"])),
            ("install_pending", json!(["2026-01-01T00:00:00Z", true])),
            (
                "video",
                json!({"status":"recording","console":["1".repeat(32),123]}),
            ),
        ] {
            let mut raw = json!(RunState::for_test());
            raw[key] = value;
            assert!(
                RunState::decode(raw, "fixture", Access::Normal).is_err(),
                "{key}"
            );
        }
    }

    #[test]
    fn guarded_claims_cannot_gain_guest_access_during_teardown() {
        let mut raw = json!(RunState::for_test());
        raw["ip"] = json!("192.0.2.1");
        let (_, normal) = RunState::decode(raw.clone(), "fixture", Access::Guarded).unwrap();
        assert_eq!(normal, Access::Normal);

        raw["outcome"] = json!(42);
        assert!(RunState::decode(raw.clone(), "fixture", normal).is_err());
        let (mut damaged, restricted) = RunState::decode(raw, "fixture", Access::Guarded).unwrap();
        assert_eq!(restricted, Access::OwnershipOnly);
        assert!(damaged.ip.is_none());

        // Publishing BLOCKED incidentally repairs the only malformed field.
        // This command must still use the hypervisor alone for teardown.
        damaged.extra.remove("outcome");
        damaged.outcome = Some(Outcome::Blocked);
        let (after, _) = RunState::decode(json!(damaged), "fixture", restricted).unwrap();
        assert!(after.ip.is_none());
        assert_eq!(after.extra["ip"], "192.0.2.1");
    }
}
