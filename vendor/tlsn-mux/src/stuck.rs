//! Visibility into parked stream operations (DEBUG diagnostics).
//!
//! Answers "which (connection, stream) is blocked, and on what operation"
//! from DEBUG logs alone. Every `Poll::Pending` return in [`Stream`]'s
//! `AsyncRead`/`AsyncWrite` impls registers `(conn, stream, op)` with the
//! park time ([`park`]); the matching `Ready` deregisters and logs how long
//! the op was parked ([`unpark`]). [`report_overdue`] logs every entry
//! parked longer than [`STUCK_THRESHOLD`]; it runs on the driver's
//! keep-alive ping tick, so it only fires while keep-alive is on and the
//! driver is alive. Hangs with a dead driver are covered by the park-time
//! logs instead (a park with no matching unblock).
//!
//! Caveats: entries are keyed by `(conn, stream, op)`, so two live handles
//! for the same stream share one entry (earliest park wins); dropping a
//! handle clears that stream's entries even if a merged sibling handle is
//! still parked. Precise enough for hang diagnosis, not a correctness
//! mechanism.
//!
//! [`Stream`]: crate::connection::Stream

use std::{collections::BTreeMap, sync::LazyLock};

use parking_lot::Mutex;
use web_time::{Duration, Instant};

use crate::{connection::Id, frame::header::StreamId};

/// Parked longer than this counts as stuck in [`report_overdue`].
pub const STUCK_THRESHOLD: Duration = Duration::from_secs(10);

/// A blocking operation a stream task can park on.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Op {
    /// `poll_read`: buffer empty, waiting for data (`shared.reader` set).
    Read,
    /// `poll_write`: no send credit left (`shared.writer` set).
    WriteCredit,
    /// `poll_activate`: slot limit reached, waiting for a free slot.
    ActivateSlot,
    /// `sender.poll_ready`: stream-command channel (capacity 10) full.
    CmdChannel,
    /// `poll_flush`: flushing the stream-command channel.
    Flush,
}

static PARKED: LazyLock<Mutex<BTreeMap<(u32, StreamId, Op), Instant>>> =
    LazyLock::new(|| Mutex::new(BTreeMap::new()));

/// The tracker is DEBUG-only diagnostics, so it must cost nothing when DEBUG
/// logging is disabled (e.g. test runs or production). Gating every entry
/// point on this keeps the global `PARKED` lock out of the hot path whenever
/// no one can observe the output — otherwise the extra cross-thread mutex
/// perturbs timing-sensitive workloads.
#[inline]
fn enabled() -> bool {
    log::log_enabled!(log::Level::Debug)
}

/// Record that `(conn, stream)` parked on `op`. Keeps the earliest park
/// time when several handles share one stream.
pub(crate) fn park(conn: Id, stream: StreamId, op: Op) {
    if !enabled() {
        return;
    }
    PARKED
        .lock()
        .entry((conn.as_u32(), stream, op))
        .or_insert_with(Instant::now);
    log::debug!("(Stream {conn}/{stream}): parking on {op:?}");
}

/// Clear the `(conn, stream, op)` entry, logging how long it was parked.
pub(crate) fn unpark(conn: Id, stream: StreamId, op: Op) {
    if !enabled() {
        return;
    }
    if let Some(since) = PARKED.lock().remove(&(conn.as_u32(), stream, op)) {
        log::debug!(
            "(Stream {conn}/{stream}): {op:?} unblocked after {:?}",
            since.elapsed()
        );
    }
}

/// Clear every entry for `(conn, stream)`. Called when a handle drops; see
/// the module docs for the merged-sibling caveat.
pub(crate) fn clear(conn: Id, stream: StreamId) {
    if !enabled() {
        return;
    }
    let conn = conn.as_u32();
    PARKED
        .lock()
        .retain(|(c, s, _), _| !(*c == conn && *s == stream));
}

/// Log every entry parked longer than [`STUCK_THRESHOLD`].
pub fn report_overdue() {
    if !enabled() {
        return;
    }
    for ((conn, stream, op), since) in PARKED.lock().iter() {
        let parked = since.elapsed();
        if parked >= STUCK_THRESHOLD {
            log::debug!("stuck? conn={conn:08x} stream={stream} op={op:?} parked={parked:?}");
        }
    }
}

/// Currently parked entries, for on-demand inspection by hosts.
pub fn snapshot() -> Vec<String> {
    PARKED
        .lock()
        .iter()
        .map(|((conn, stream, op), since)| {
            format!(
                "conn={conn:08x} stream={stream} op={op:?} parked={:?}",
                since.elapsed()
            )
        })
        .collect()
}
