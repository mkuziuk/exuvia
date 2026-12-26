//! Only the running phase grants desktop access. Teardown retains the
//! readiness receipt as history without restoring a live session.
use super::RunState;
use crate::{Error, Result, Status, Timestamp, lifecycle::Guest, now};
use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
#[serde(
    tag = "status",
    content = "session",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub(super) enum Lifecycle {
    Created,
    Starting { vm_start_at: Timestamp },
    Running(Ready),
    Blocked(History),
    Stopping(History),
    CleanupFailed(Closed),
    Kept(Closed),
    Deleted(Closed),
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Ready {
    vm_start_at: Timestamp,
    guest: GuestReceipt,
}

// A successful inventory can arrive before the console or input checks.
// Only the shared transition can certify the time the desktop became usable.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct GuestReceipt {
    ready_at: Timestamp,
    #[serde(flatten)]
    details: Guest,
}

// A readiness receipt always has a boot time. Interrupted starts may have
// only the boot time and preflight refusals have neither.
#[derive(Debug, Serialize, Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub(super) enum History {
    Ready(Ready),
    Started { vm_start_at: Timestamp },
    Empty {},
}

#[derive(Debug, Serialize, Deserialize)]
pub(super) struct Closed {
    finished_at: Timestamp,
    #[serde(flatten)]
    history: History,
}

use Lifecycle::*;

impl RunState {
    pub fn status(&self) -> Status {
        match self.lifecycle {
            Created => Status::Created,
            Starting { .. } => Status::Starting,
            Running(_) => Status::Running,
            Blocked(_) => Status::Blocked,
            Stopping(_) => Status::Stopping,
            Kept(_) => Status::Kept,
            Deleted(_) => Status::Deleted,
            CleanupFailed(_) => Status::CleanupFailed,
        }
    }

    pub fn guest(&self) -> Option<&Guest> {
        self.receipt().map(|r| &r.details)
    }

    pub fn ready_at(&self) -> Option<&Timestamp> {
        self.receipt().map(|r| &r.ready_at)
    }

    fn receipt(&self) -> Option<&GuestReceipt> {
        match &self.lifecycle {
            Running(ready) => Some(&ready.guest),
            Blocked(h)
            | Stopping(h)
            | Kept(Closed { history: h, .. })
            | Deleted(Closed { history: h, .. })
            | CleanupFailed(Closed { history: h, .. }) => match h {
                History::Ready(ready) => Some(&ready.guest),
                History::Started { .. } | History::Empty {} => None,
            },
            Created | Starting { .. } => None,
        }
    }

    pub fn finished_at(&self) -> Option<&Timestamp> {
        match &self.lifecycle {
            Kept(end) | Deleted(end) | CleanupFailed(end) => Some(&end.finished_at),
            _ => None,
        }
    }

    pub fn begin(&mut self, vm_start_at: Timestamp) -> Result<()> {
        if !matches!(self.lifecycle, Created) {
            return Err(Error::blocked("only a created run can start"));
        }
        self.lifecycle = Starting { vm_start_at };
        Ok(())
    }

    pub fn ready(&mut self, guest: Guest) -> Result<()> {
        if guest.architecture != self.checked_target()?.architecture {
            return Err(Error::blocked(
                "guest architecture differs from its recorded target",
            ));
        }
        let Starting { vm_start_at } = &self.lifecycle else {
            return Err(Error::blocked("cannot mark a guest ready before startup"));
        };
        self.lifecycle = Running(Ready {
            vm_start_at: vm_start_at.clone(),
            guest: GuestReceipt {
                ready_at: now(),
                details: guest,
            },
        });
        Ok(())
    }

    fn take_history(&mut self) -> Result<History> {
        Ok(match std::mem::replace(&mut self.lifecycle, Created) {
            Starting { vm_start_at } => History::Started { vm_start_at },
            Running(ready) => History::Ready(ready),
            Blocked(h) | Stopping(h) => h,
            Kept(end) | CleanupFailed(end) => end.history,
            phase @ (Created | Deleted(_)) => {
                self.lifecycle = phase;
                return Err(Error::blocked("this run does not own a guest"));
            }
        })
    }

    pub fn block_start(&mut self, reason: String) -> Result<()> {
        if !matches!(self.lifecycle, Starting { .. } | Running(_)) {
            return Err(Error::blocked("the run is no longer starting"));
        }
        self.lifecycle = Blocked(self.take_history()?);
        self.blocked_reason = Some(reason);
        Ok(())
    }

    pub fn stop(&mut self) -> Result<()> {
        self.lifecycle = Stopping(self.take_history()?);
        Ok(())
    }

    pub fn finish(&mut self, status: Status) -> Result<()> {
        let close = match status {
            Status::Kept => Kept,
            Status::CleanupFailed => CleanupFailed,
            Status::Deleted => Deleted,
            _ => return Err(Error::blocked("invalid cleanup result")),
        };
        let history = match &mut self.lifecycle {
            Created if status == Status::Deleted => History::Empty {},
            Stopping(h) => std::mem::replace(h, History::Empty {}),
            _ => return Err(Error::blocked("cannot finish before stopping the guest")),
        };
        self.lifecycle = close(Closed {
            finished_at: now(),
            history,
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Access;
    use serde_json::json;

    fn roundtrip(state: &RunState) {
        let wire = json!(state);
        let (again, access) = RunState::decode(wire.clone(), "fixture", Access::Normal).unwrap();
        assert_eq!(access, Access::Normal);
        assert_eq!(state.status(), again.status());
        assert_eq!(json!(again), wire);
        assert!(!again.extra.contains_key("status"));
        assert!(!again.extra.contains_key("session"));
    }

    fn running() -> RunState {
        let mut state = RunState::for_test();
        state.begin(now()).unwrap();
        state.ready(Guest::for_test()).unwrap();
        state
    }

    #[test]
    fn only_a_started_guest_can_become_ready_and_only_once() {
        let mut s = RunState::for_test();
        assert!(s.ready(Guest::for_test()).is_err());
        assert!(s.stop().is_err());
        assert!(s.finish(Status::Kept).is_err());
        roundtrip(&s);
        s.begin(now()).unwrap();
        roundtrip(&s);
        assert!(s.begin(now()).is_err());
        assert!(s.finish(Status::Deleted).is_err());
        let mut wrong = Guest::for_test();
        wrong.architecture = "x86_64".into();
        assert!(s.ready(wrong).is_err());
        assert_eq!(s.status(), Status::Starting);
        s.ready(Guest::for_test()).unwrap();
        roundtrip(&s);
        assert!(s.ready(Guest::for_test()).is_err());
        assert!(s.finish(Status::Deleted).is_err());
    }

    #[test]
    fn readiness_is_stamped_by_the_transition_after_all_probes() {
        let mut s = RunState::for_test();
        s.begin(now()).unwrap();
        let probe = Guest::for_test();
        assert!(json!(probe).get("ready_at").is_none());
        assert_eq!(s.ready_at(), None);
        s.ready(probe).unwrap();
        let receipt = json!(s);
        assert_eq!(
            receipt["session"]["guest"]["ready_at"],
            json!(s.ready_at().unwrap())
        );
        for malformed in ["ready_at", "architecture"] {
            let mut record = receipt.clone();
            record["session"]["guest"]
                .as_object_mut()
                .unwrap()
                .remove(malformed);
            assert!(RunState::decode(record, "fixture", Access::Normal).is_err());
        }
    }

    #[test]
    fn cleanup_preserves_readiness_without_reopening_guest_access() {
        let mut s = running();
        let receipt = json!(s.receipt());
        for result in [Status::CleanupFailed, Status::Kept, Status::Deleted] {
            s.stop().unwrap();
            s.stop().unwrap();
            assert!(s.ready(Guest::for_test()).is_err());
            roundtrip(&s);
            s.finish(result).unwrap();
            assert_eq!(receipt, json!(s.receipt()));
            assert!(s.finished_at().is_some());
            assert!(s.begin(now()).is_err());
            roundtrip(&s);
        }
        assert!(s.stop().is_err());
        assert!(s.finish(Status::Kept).is_err());
        roundtrip(&s);
    }

    #[test]
    fn interrupted_start_can_be_deleted_without_a_ready_guest() {
        let mut s = RunState::for_test();
        s.begin(now()).unwrap();
        s.block_start("boot failed".into()).unwrap();
        roundtrip(&s);
        s.stop().unwrap();
        s.finish(Status::Deleted).unwrap();
        assert!(s.guest().is_none());
        roundtrip(&s);
    }

    #[test]
    fn empty_history_cannot_hide_a_malformed_boot_or_guest_receipt() {
        let mut raw = json!(RunState::for_test());
        for status in ["stopping", "deleted"] {
            raw["status"] = json!(status);
            raw["session"] = if status == "deleted" {
                json!({"finished_at":now()})
            } else {
                json!({})
            };
            let decode = |record| RunState::decode(record, "fixture", Access::Normal);
            let (state, _) = decode(raw.clone()).unwrap();
            assert!(state.guest().is_none());
            assert_eq!(json!(state), raw);
            for key in ["vm_start_at", "guest"] {
                let mut damaged = raw.clone();
                damaged["session"][key] = json!(null);
                assert!(decode(damaged).is_err());
            }
        }
    }

    #[test]
    fn damaged_session_never_synthesizes_readiness_or_ownership() {
        let good = json!(running());
        let mut wire = good.clone();
        let now = now();
        for session in [
            json!(null),
            json!([now, good["session"]["guest"]]),
            json!({"vm_start_at":now}),
            json!({"guest":good["session"]["guest"]}),
            json!({"vm_start_at":now, "guest":[now,"arm64","test"]}),
            json!({"vm_start_at":now, "guest":{"ready_at":now,"architecture":"arm64"}}),
            json!({"vm_start_at":now, "guest":good["session"]["guest"],"finished_at":now}),
        ] {
            wire["session"] = session.clone();
            assert!(RunState::decode(wire.clone(), "fixture", Access::Normal).is_err());
            let (s, access) = RunState::decode(wire.clone(), "fixture", Access::Cleanup).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert_eq!(s.extra["damaged_session"], session);
            assert!(s.guest().is_none());
            assert!(s.tart_clone_confirmed.is_none());
            assert!(s.blocked_reason.is_some());
        }
        // A bad session on a preflight or a closed run must never be treated
        // as a live clone, even if a matching destination now exists.
        wire["status"] = json!("created");
        let (s, access) = RunState::decode(wire.clone(), "fixture", Access::Cleanup).unwrap();
        assert_eq!(access, Access::OwnershipOnly);
        assert_eq!(s.status(), Status::Created);
        wire["session"] = json!("invalid");
        for bad in [
            json!("deleted"),
            json!("unknown"),
            json!(null),
            json!({"running": {}}),
        ] {
            wire["status"] = bad;
            assert!(RunState::decode(wire.clone(), "fixture", Access::Cleanup).is_err());
        }
    }
}
