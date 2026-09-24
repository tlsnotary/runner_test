//! Temporary diagnostics for the browser/worker hang investigation.
//!
//! Nothing here is emitted unless DEBUG logging is enabled, so it is a no-op
//! in normal builds. It exists to answer two questions about a hang:
//!
//! 1. Does an mpz task bound to a given context ever start, and does it ever
//!    finish? (A `mpz-task <id> start` without a matching `end` is a task that
//!    is still alive — blocked or spinning.)
//! 2. Does the thread pool have runnable work but no free worker? (`queued`
//!    counts tasks handed to the pool whose body has not started.)

use std::sync::atomic::{AtomicU64, Ordering};

use crate::ContextId;

/// Tasks handed to the pool.
static SPAWNED: AtomicU64 = AtomicU64::new(0);
/// Task bodies that have begun executing.
static STARTED: AtomicU64 = AtomicU64::new(0);
/// Task bodies that have finished or been cancelled.
static FINISHED: AtomicU64 = AtomicU64::new(0);
/// Worker threads currently inside a task body.
static BUSY: AtomicU64 = AtomicU64::new(0);

/// Returns `true` when diagnostic logging is enabled.
#[inline]
pub fn enabled() -> bool {
    log::log_enabled!(log::Level::Debug)
}

/// Returns `(spawned, started, finished, busy)`.
#[inline]
pub fn snapshot() -> (u64, u64, u64, u64) {
    (
        SPAWNED.load(Ordering::Relaxed),
        STARTED.load(Ordering::Relaxed),
        FINISHED.load(Ordering::Relaxed),
        BUSY.load(Ordering::Relaxed),
    )
}

/// Records that a task was handed to the pool.
#[inline]
pub fn scheduled() {
    SPAWNED.fetch_add(1, Ordering::Relaxed);
}

/// Records that a worker began running a task body.
#[inline]
pub fn worker_busy() {
    BUSY.fetch_add(1, Ordering::Relaxed);
}

/// Records that a worker finished running a task body.
#[inline]
pub fn worker_idle() {
    BUSY.fetch_sub(1, Ordering::Relaxed);
}

/// Logs a one-line summary of the pool/task state, tagged with `tag`.
pub fn log_snapshot(tag: &str) {
    if !enabled() {
        return;
    }
    let (spawned, started, finished, busy) = snapshot();
    log::debug!(
        "mpz-pool {tag}: queued={} inflight={} busy={busy} spawned={spawned} started={started} finished={finished}",
        spawned.saturating_sub(started),
        started.saturating_sub(finished),
    );
}

/// Guard that logs the start and end (including cancellation) of an mpz task
/// bound to `ctx`.
///
/// A `start` line with no matching `end` means the task never completed.
pub struct TaskGuard {
    id: u64,
    ctx: ContextId,
}

impl TaskGuard {
    /// Creates the guard, logging the task start immediately.
    pub fn new(ctx: ContextId) -> Self {
        let id = STARTED.fetch_add(1, Ordering::Relaxed) + 1;
        if enabled() {
            let (spawned, started, finished, busy) = snapshot();
            log::debug!(
                "mpz-task {id} start ctx={ctx} queued={} inflight={} busy={busy} spawned={spawned} started={started} finished={finished}",
                spawned.saturating_sub(started),
                started.saturating_sub(finished),
            );
        }
        Self { id, ctx }
    }
}

impl Drop for TaskGuard {
    fn drop(&mut self) {
        FINISHED.fetch_add(1, Ordering::Relaxed);
        if enabled() {
            let (spawned, started, finished, busy) = snapshot();
            log::debug!(
                "mpz-task {} end ctx={} queued={} inflight={} busy={busy} spawned={spawned} started={started} finished={finished}",
                self.id,
                self.ctx,
                spawned.saturating_sub(started),
                started.saturating_sub(finished),
            );
        }
    }
}
