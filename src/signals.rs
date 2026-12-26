//! Signals set a flag. Cleanup and the publication of evidence stay in normal
//! control flow, where processes can be reaped and locks released safely.
use std::sync::{
    Arc, LazyLock,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

use crate::{Error, Result};
use signal_hook::{
    consts::{SIGHUP, SIGINT, SIGTERM},
    flag,
};

static SIGNAL: LazyLock<Arc<AtomicUsize>> = LazyLock::new(Default::default);
static CLEANING: AtomicBool = AtomicBool::new(false);

pub fn install() -> Result<()> {
    for signal in [SIGHUP, SIGINT, SIGTERM] {
        flag::register_usize(signal, SIGNAL.clone(), signal as usize)?;
    }
    Ok(())
}

pub fn check_interrupted() -> Result<()> {
    let signal = SIGNAL.load(Ordering::Relaxed) as i32;
    if signal != 0 && !cleaning() {
        return Err(Error::new(128 + signal, "interrupted"));
    }
    Ok(())
}

pub fn cleaning() -> bool {
    CLEANING.load(Ordering::Relaxed)
}

pub fn cleanup<T>(operation: impl FnOnce() -> T) -> T {
    let previous = CLEANING.swap(true, Ordering::Relaxed);
    let result = operation();
    CLEANING.store(previous, Ordering::Relaxed);
    result
}
