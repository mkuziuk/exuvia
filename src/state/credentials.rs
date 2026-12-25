//! An unresolved field is tracked until the same field confirms a clear.
//! Never treat missing credential history as a non-secret run.
use super::{CredentialCleanup as Cleanup, RunState};
use crate::video::Video;
use crate::{Error, Result, lowercase_sha256, now};
use serde::{Deserialize, Serialize};
#[cfg(test)]
use serde_json::json;
use serde_json::{Map, Value};

#[derive(Debug, Deserialize, Serialize)]
pub struct CredentialUse {
    pub alias: String,
    used_at: String,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

fn invalid() -> Error {
    Error::blocked("invalid recorded credential policy")
}

impl RunState {
    fn video_omitted(&self) -> bool {
        matches!(self.video, Some(Video::Omitted {}))
    }

    pub fn omit_video(&mut self) {
        self.video = Some(Video::Omitted {});
        self.secret_bearing = Some(true);
    }

    pub fn secret_bearing(&self) -> Result<bool> {
        let bearing = self.secret_bearing.ok_or_else(invalid)?;
        let uses = self.secret_uses.as_ref().ok_or_else(invalid)?;
        let fields = self.secret_pending_fields.as_deref().unwrap_or_default();
        if fields.iter().any(|id| !lowercase_sha256(id))
            || (self.secret_pending_fields.is_some() && uses.is_empty())
            || (!fields.is_empty() && self.secret_cleanup_safe())
            || (!bearing
                && (!uses.is_empty()
                    || self.video_omitted()
                    || self.secret_failure.is_some()
                    || self.secret_cleanup.is_some()
                    || self.secret_field_cleared_at.is_some()))
        {
            return Err(invalid());
        }
        Ok(bearing)
    }

    pub fn confirmed_nonsecret(&self) -> bool {
        matches!(self.secret_bearing(), Ok(false))
    }

    pub fn secret_cleanup_safe(&self) -> bool {
        self.secret_cleanup == Some(Cleanup::Safe)
    }

    pub fn unconfirmed_credential(&self) -> bool {
        self.secret_failure.is_some()
            || matches!(
                self.secret_cleanup,
                Some(Cleanup::Unsafe | Cleanup::Unconfirmed)
            )
    }

    // Recording stops before Keychain lookup. A failed first lookup leaves
    // no populated field, but still requires the sensitive evidence policy.
    pub fn untracked_credential(&self) -> bool {
        self.secret_bearing == Some(true)
            && self.secret_pending_fields.is_none()
            && !(self.video_omitted() && self.secret_uses.as_ref().is_some_and(Vec::is_empty))
    }

    pub fn begin_entry(&mut self, alias: &str, id: &str) -> Result<()> {
        self.secret_bearing()?;
        if self.unconfirmed_credential() || self.untracked_credential() || !lowercase_sha256(id) {
            return Err(invalid());
        }
        let fields = self.secret_pending_fields.get_or_insert_default();
        if !fields.iter().any(|f| f == id) {
            fields.push(id.into());
        }
        self.secret_uses
            .as_mut()
            .ok_or_else(invalid)?
            .push(CredentialUse {
                alias: alias.into(),
                used_at: now(),
                extra: Map::new(),
            });
        self.secret_bearing = Some(true);
        self.secret_field_cleared_at = None;
        self.secret_cleanup = Some(Cleanup::Unconfirmed);
        Ok(())
    }

    fn pending_fields(&mut self, id: &str) -> Result<&mut Vec<String>> {
        if !self.secret_bearing()?
            || self.secret_cleanup == Some(Cleanup::Unsafe)
            || self.secret_failure.is_some()
        {
            return Err(invalid());
        }
        self.secret_pending_fields
            .as_mut()
            .filter(|fields| fields.iter().any(|f| f == id))
            .ok_or_else(invalid)
    }

    pub fn begin_clear(&mut self, id: &str) -> Result<()> {
        self.pending_fields(id)?;
        self.secret_cleanup = Some(Cleanup::Unconfirmed);
        Ok(())
    }

    pub fn confirm_entry(&mut self, id: &str) -> Result<()> {
        if self.secret_cleanup != Some(Cleanup::Unconfirmed) {
            return Err(invalid());
        }
        self.pending_fields(id)?;
        self.secret_cleanup = None;
        Ok(())
    }

    pub fn confirm_clear(&mut self, id: &str) -> Result<()> {
        if self.secret_cleanup != Some(Cleanup::Unconfirmed) {
            return Err(invalid());
        }
        let fields = self.pending_fields(id)?;
        fields.retain(|f| f != id);
        self.secret_cleanup = if fields.is_empty() {
            self.secret_field_cleared_at = Some(now());
            Some(Cleanup::Safe)
        } else {
            None
        };
        Ok(())
    }

    pub fn fail_credential(&mut self, reason: &str) {
        self.extra.remove("secret_cleanup");
        self.extra.remove("secret_failure");
        self.secret_cleanup = Some(Cleanup::Unsafe);
        self.secret_failure = Some(reason.into());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_fields_survive_recovery_but_never_authorize_entry_or_capture() {
        for (key, value) in [
            ("secret_bearing", json!("false")),
            ("secret_uses", json!([{}])),
            ("secret_pending_fields", Value::Null),
            ("secret_pending_fields", json!([])),
            ("secret_pending_fields", json!(["bad"])),
            ("secret_cleanup", Value::Null),
            ("secret_cleanup", json!({"safe":null})),
        ] {
            let mut raw = json!(RunState::for_test());
            raw[key] = value.clone();
            let (mut loaded, _) =
                RunState::decode(raw, "fixture", crate::state::Access::Cleanup).unwrap();
            assert!(!loaded.confirmed_nonsecret());
            assert!(!loaded.secret_cleanup_safe());
            assert!(loaded.begin_entry("fixture", &"a".repeat(64)).is_err());
            assert_eq!(json!(loaded)[key], value);
        }
    }

    #[test]
    fn video_omission_only_explains_missing_fields_before_first_use() {
        let mut s = RunState::for_test();
        assert!(s.confirmed_nonsecret());
        s.omit_video();
        assert!(!s.untracked_credential());
        assert!(!s.confirmed_nonsecret());
        let id = "a".repeat(64);
        s.begin_entry("fixture", &id).unwrap();
        s.confirm_entry(&id).unwrap();
        s.secret_pending_fields = None;
        assert!(s.untracked_credential());
        assert!(s.begin_entry("fixture", &id).is_err());
        assert!(s.begin_clear(&id).is_err());
    }

    #[test]
    fn only_a_matching_in_flight_action_can_be_acknowledged() {
        let mut s = RunState::for_test();
        let (first, second) = ("a".repeat(64), "b".repeat(64));
        s.begin_entry("fixture", &first).unwrap();
        assert!(s.unconfirmed_credential());
        assert!(s.confirm_entry(&second).is_err());
        s.confirm_entry(&first).unwrap();
        assert!(s.confirm_clear(&first).is_err());
        s.secret_uses.as_mut().unwrap()[0]
            .extra
            .insert("extension".into(), json!(42));
        s.begin_entry("fixture", &second).unwrap();
        s.confirm_entry(&second).unwrap();
        assert_eq!(json!(s)["secret_uses"][0]["extension"], 42);
        s.begin_clear(&first).unwrap();
        s.confirm_clear(&first).unwrap();
        assert!(!s.secret_cleanup_safe());
        s.begin_clear(&second).unwrap();
        s.confirm_clear(&second).unwrap();
        assert!(s.secret_cleanup_safe());
        assert!(s.secret_bearing().unwrap());
        s.begin_entry("fixture", &first).unwrap();
        s.fail_credential("delivery failed");
        assert!(s.confirm_entry(&first).is_err());
        assert!(s.begin_clear(&first).is_err());
    }
}
