//! A use identifies only the alias and the digest of its verified field.
//! A clear acknowledges every outstanding use of exactly that field.
use super::RunState;
use crate::video::Video;
use crate::{Error, Result, lowercase_sha256, now, safe_name};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct CredentialUse {
    alias: String,
    #[serde(deserialize_with = "super::timestamp")]
    used_at: String,
    field: String,
    #[serde(
        default,
        deserialize_with = "super::optional_timestamp",
        skip_serializing_if = "Option::is_none"
    )]
    cleared_at: Option<String>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

impl CredentialUse {
    fn pending(&self, id: &str) -> bool {
        self.field == id && self.cleared_at.is_none()
    }

    fn valid(&self) -> bool {
        safe_name(&self.alias, 64) && lowercase_sha256(&self.field)
    }
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum Credentials {
    Unused {},
    // Recording was discarded before the first lookup. No use to report yet.
    Omitted {},
    // Only the last use is in flight. Earlier fields may still need a clear.
    Entering {
        uses: Vec<CredentialUse>,
    },
    Pending {
        uses: Vec<CredentialUse>,
    },
    Clearing {
        uses: Vec<CredentialUse>,
        field: String,
    },
    Cleared {
        uses: Vec<CredentialUse>,
    },
    Unsafe {
        uses: Vec<CredentialUse>,
        reason: String,
    },
}

impl Credentials {
    fn uses(&self) -> &[CredentialUse] {
        match self {
            Self::Unused {} | Self::Omitted {} => &[],
            Self::Entering { uses }
            | Self::Pending { uses }
            | Self::Clearing { uses, .. }
            | Self::Cleared { uses }
            | Self::Unsafe { uses, .. } => uses,
        }
    }
}

fn invalid() -> Error {
    Error::blocked("invalid recorded credential policy")
}

impl RunState {
    pub fn omit_video(&mut self) {
        self.video = Some(Video::Omitted {});
        if matches!(self.credentials, Some(Credentials::Unused {})) {
            self.credentials = Some(Credentials::Omitted {});
        }
    }

    pub fn secret_bearing(&self) -> Result<bool> {
        use Credentials::*;
        let credentials = self.credentials.as_ref().ok_or_else(invalid)?;
        let retired = matches!(self.video, Some(Video::Omitted {} | Video::Failed {}));
        let valid = match credentials {
            Unused {} if !matches!(self.video, Some(Video::Omitted {})) => return Ok(false),
            Unused {} => false,
            Omitted {} => retired,
            Unsafe { reason, .. } => !reason.is_empty(),
            _ if self.video.is_some() && !retired => false,
            Entering { uses } => uses.last().is_some_and(|u| u.cleared_at.is_none()),
            Pending { uses } => uses.iter().any(|u| u.cleared_at.is_none()),
            Clearing { uses, field } => uses.iter().any(|u| u.pending(field)),
            Cleared { uses } => !uses.is_empty() && uses.iter().all(|u| u.cleared_at.is_some()),
        };
        if !valid || !credentials.uses().iter().all(CredentialUse::valid) {
            return Err(invalid());
        }
        Ok(true)
    }

    pub fn credential_aliases(&self) -> impl Iterator<Item = &str> {
        self.credentials
            .iter()
            .flat_map(Credentials::uses)
            .map(|u| u.alias.as_str())
    }

    pub fn confirmed_nonsecret(&self) -> bool {
        matches!(self.secret_bearing(), Ok(false))
    }

    pub fn secret_cleanup_safe(&self) -> bool {
        matches!(self.credentials, Some(Credentials::Cleared { .. }))
    }

    pub fn unconfirmed_credential(&self) -> bool {
        use Credentials::*;
        matches!(
            self.credentials,
            Some(Entering { .. } | Clearing { .. } | Unsafe { .. })
        )
    }

    pub fn begin_entry(&mut self, alias: &str, id: &str) -> Result<()> {
        use Credentials::*;
        if !safe_name(alias, 64)
            || !lowercase_sha256(id)
            || !matches!(self.video, None | Some(Video::Omitted {}))
        {
            return Err(invalid());
        }
        let mut uses = match self.credentials.as_mut().ok_or_else(invalid)? {
            Unused {} | Omitted {} => Vec::new(),
            Pending { uses } | Cleared { uses } => std::mem::take(uses),
            _ => return Err(invalid()),
        };
        uses.push(CredentialUse {
            alias: alias.into(),
            used_at: now(),
            field: id.into(),
            cleared_at: None,
            extra: Map::new(),
        });
        self.credentials = Some(Entering { uses });
        Ok(())
    }

    pub fn confirm_entry(&mut self, id: &str) -> Result<()> {
        let Some(Credentials::Entering { uses }) = &mut self.credentials else {
            return Err(invalid());
        };
        if !uses.last().is_some_and(|u| u.pending(id)) {
            return Err(invalid());
        }
        self.credentials = Some(Credentials::Pending {
            uses: std::mem::take(uses),
        });
        Ok(())
    }

    pub fn begin_clear(&mut self, id: &str) -> Result<()> {
        let Some(Credentials::Pending { uses }) = &mut self.credentials else {
            return Err(invalid());
        };
        if !uses.iter().any(|u| u.pending(id)) {
            return Err(invalid());
        }
        self.credentials = Some(Credentials::Clearing {
            uses: std::mem::take(uses),
            field: id.into(),
        });
        Ok(())
    }

    pub fn confirm_clear(&mut self, id: &str) -> Result<()> {
        let Some(Credentials::Clearing { uses, field }) = &mut self.credentials else {
            return Err(invalid());
        };
        if field != id {
            return Err(invalid());
        }
        let mut uses = std::mem::take(uses);
        let cleared = now();
        for receipt in uses.iter_mut().filter(|u| u.pending(id)) {
            receipt.cleared_at = Some(cleared.clone());
        }
        self.credentials = Some(if uses.iter().any(|u| u.cleared_at.is_none()) {
            Credentials::Pending { uses }
        } else {
            Credentials::Cleared { uses }
        });
        Ok(())
    }

    pub fn fail_credential(&mut self, reason: &str) {
        // A guarded clear may have recovered only the ownership fields.
        let prior = self.credentials.take().or_else(|| {
            self.extra
                .remove("credentials")
                .as_ref()
                .and_then(crate::json::object)
        });
        let uses = prior
            .iter()
            .flat_map(Credentials::uses)
            .filter(|u| u.valid())
            .cloned()
            .collect();
        self.credentials = Some(Credentials::Unsafe {
            uses,
            reason: reason.into(),
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Access;
    use serde_json::json;

    fn load(raw: Value) -> RunState {
        RunState::decode(raw, "fixture", Access::Normal).unwrap().0
    }

    #[test]
    fn malformed_fields_survive_recovery_but_never_authorize_entry_or_capture() {
        let id = "a".repeat(64);
        let receipt = json!({"alias":"fixture", "used_at":now(), "field":id});
        let cleared = json!({"alias":"fixture", "used_at":now(), "field":id, "cleared_at":now()});
        for policy in [
            Value::Null,
            json!("unused"),
            json!(["unused"]),
            json!({"status":"unused", "uses":[]}),
            json!({"status":"omitted"}),
            json!({"status":"pending"}),
            json!({"status":"pending","uses":[]}),
            json!({"status":"pending","uses":[["fixture",now(),id]]}),
            json!({"status":"pending","uses":[{"alias":"fixture","used_at":now()}]}),
            json!({"status":"pending","uses":[{"alias":"fixture","used_at":now(),"field":"bad"}]}),
            json!({"status":"pending","uses":[{"alias":"fixture","used_at":"bad","field":id}]}),
            json!({"status":"pending","uses":[{"alias":"bad name","used_at":now(),"field":id}]}),
            json!({"status":"pending","uses":[{"alias":"fixture","used_at":now(),"field":id,"cleared_at":null}]}),
            json!({"status":"pending","uses":[cleared]}),
            json!({"status":"entering","uses":[receipt,cleared]}),
            json!({"status":"clearing","uses":[receipt],"field":"b".repeat(64)}),
            json!({"status":"cleared","uses":[]}),
            json!({"status":"cleared","uses":[receipt]}),
            json!({"status":"cleared","uses":[{"alias":"fixture","used_at":now(),"field":id,"cleared_at":"bad"}]}),
            json!({"status":"unsafe","uses":[]}),
        ] {
            let mut raw = json!(RunState::for_test());
            raw["credentials"] = policy.clone();
            assert!(
                RunState::decode(raw.clone(), "fixture", Access::Normal).is_err(),
                "{policy}"
            );
            let (mut damaged, access) = RunState::decode(raw, "fixture", Access::Cleanup).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert!(!damaged.confirmed_nonsecret());
            assert!(!damaged.secret_cleanup_safe());
            assert!(damaged.begin_entry("fixture", &id).is_err());
            assert!(damaged.begin_clear(&id).is_err());
            assert_eq!(json!(damaged)["credentials"], policy);
        }
    }

    #[test]
    fn missing_or_contradictory_recording_policy_forbids_capture() {
        let mut raw = json!(RunState::for_test());
        raw.as_object_mut().unwrap().remove("credentials");
        assert!(RunState::decode(raw, "fixture", Access::Normal).is_err());
        let mut state = RunState::for_test();
        state.video = Some(Video::Omitted {});
        assert!(!state.confirmed_nonsecret());
        state.omit_video();
        state.begin_entry("fixture", &"a".repeat(64)).unwrap();
        state.video = Some(Video::Recording { console: None });
        assert!(state.secret_bearing().is_err());
        assert!(RunState::decode(json!(state), "fixture", Access::Normal).is_err());
    }

    #[test]
    fn an_omission_without_lookup_cannot_replace_a_prior_receipt() {
        let mut state = RunState::for_test();
        assert!(state.confirmed_nonsecret());
        let id = "a".repeat(64);
        state.video = Some(Video::Recording { console: None });
        assert!(state.begin_entry("fixture", &id).is_err());
        state.omit_video();
        assert!(!state.confirmed_nonsecret());
        assert_eq!(state.credential_aliases().count(), 0);
        state.begin_entry("fixture", &id).unwrap();
        state.confirm_entry(&id).unwrap();
        let mut raw = json!(state);
        raw["credentials"]["uses"][0]["extension"] = json!(42);
        let mut state = load(raw);
        state.omit_video();
        assert_eq!(json!(state)["credentials"]["uses"][0]["extension"], 42);
        assert!(state.credential_aliases().eq(["fixture"]));
        state.begin_clear(&id).unwrap();
        state.confirm_clear(&id).unwrap();
        assert!(state.secret_cleanup_safe());
        assert!(!state.confirmed_nonsecret());
    }

    #[test]
    fn only_a_matching_in_flight_action_can_be_acknowledged() {
        let mut state = RunState::for_test();
        let (first, second) = ("a".repeat(64), "b".repeat(64));
        state.begin_entry("fixture", &first).unwrap();
        assert!(state.unconfirmed_credential());
        assert!(state.begin_clear(&first).is_err());
        assert!(state.confirm_clear(&first).is_err());
        assert!(state.confirm_entry(&second).is_err());
        state.confirm_entry(&first).unwrap();
        state.begin_entry("fixture", &second).unwrap();
        let mut state = load(json!(state));
        assert!(state.confirm_entry(&first).is_err());
        assert!(state.begin_clear(&first).is_err());
        state.confirm_entry(&second).unwrap();
        state.begin_clear(&first).unwrap();
        let mut state = load(json!(state));
        assert!(state.unconfirmed_credential());
        assert!(state.confirm_entry(&first).is_err());
        assert!(state.confirm_clear(&second).is_err());
        assert!(state.begin_entry("fixture", &first).is_err());
        state.confirm_clear(&first).unwrap();
        assert!(!state.secret_cleanup_safe());
        assert!(state.begin_clear(&first).is_err());
        state.begin_clear(&second).unwrap();
        state.confirm_clear(&second).unwrap();
        assert!(state.secret_cleanup_safe());
        state.begin_entry("fixture", &first).unwrap();
        assert!(!state.secret_cleanup_safe());
        state.fail_credential("delivery failed");
        assert!(state.unconfirmed_credential());
        assert!(state.confirm_entry(&first).is_err());
        assert!(state.begin_clear(&first).is_err());
    }
}
