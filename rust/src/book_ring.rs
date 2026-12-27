//! Top-8 quote ladder, integer microprice and a single-producer single-consumer ring.

use core::cell::{Cell, UnsafeCell};
use core::mem::{MaybeUninit, offset_of};
use core::sync::atomic::{AtomicUsize, Ordering, fence};

use crate::simd_parser::{TickerMsg, fold};

pub const LEVELS: usize = 8;
/// Price of an empty slot. Its quantity is 0. `NO_ASK` is above every `Fixed9` price. With
/// `i64::MAX` rustc calls `memset_pattern16` on macOS; equal bytes are filled inline.
pub const NO_BID: i64 = 0;
pub const NO_ASK: i64 = 0x7F7F_7F7F_7F7F_7F7F;

/// The last eight best quotes per side that newer quotes have not crossed, best first. This is
/// not market depth: a book ticker carries the top of the book only. 256 bytes, two 128-byte lines.
#[repr(C, align(128))]
#[derive(Clone)]
pub struct FlatBook {
    pub bid_px: [i64; LEVELS],
    pub bid_qty: [i64; LEVELS],
    pub ask_px: [i64; LEVELS],
    pub ask_qty: [i64; LEVELS],
}
const _: () = assert!(size_of::<FlatBook>() == 256 && align_of::<FlatBook>() == 128);

impl FlatBook {
    pub const fn new() -> Self {
        Self {
            bid_px: [NO_BID; LEVELS],
            bid_qty: [0; LEVELS],
            ask_px: [NO_ASK; LEVELS],
            ask_qty: [0; LEVELS],
        }
    }

    /// A book ticker states the best price of each side. Quotes at that price or better are
    /// stale and go away; the new quote goes on top, unless its quantity is 0.
    #[inline(always)]
    pub fn apply(&mut self, m: &TickerMsg) {
        let bids = self.bid_px.iter().filter(|&&px| px >= m.bid_px).count();
        let asks = self.ask_px.iter().filter(|&&px| px <= m.ask_px).count();
        let (bid_gone, ask_gone) = (m.bid_qty == 0, m.ask_qty == 0);
        replace_top(&mut self.bid_px, bids, m.bid_px, bid_gone, NO_BID);
        replace_top(&mut self.bid_qty, bids, m.bid_qty, bid_gone, 0);
        replace_top(&mut self.ask_px, asks, m.ask_px, ask_gone, NO_ASK);
        replace_top(&mut self.ask_qty, asks, m.ask_qty, ask_gone, 0);
    }

    #[inline(always)]
    pub fn best_bid_px(&self) -> i64 {
        self.bid_px[0]
    }

    #[inline(always)]
    pub fn best_bid_qty(&self) -> i64 {
        self.bid_qty[0]
    }

    #[inline(always)]
    pub fn best_ask_px(&self) -> i64 {
        self.ask_px[0]
    }

    #[inline(always)]
    pub fn best_ask_qty(&self) -> i64 {
        self.ask_qty[0]
    }

    #[inline(always)]
    pub fn microprice(&self) -> i64 {
        compute_microprice(
            self.best_bid_px(),
            self.best_bid_qty(),
            self.best_ask_px(),
            self.best_ask_qty(),
        )
    }

    /// Folds all 32 stored values, not only the top of the book.
    pub fn fold_depth(&self, acc: u64) -> u64 {
        [&self.bid_px, &self.bid_qty, &self.ask_px, &self.ask_qty]
            .into_iter()
            .flatten()
            .fold(acc, |acc, &v| fold(acc, v as u64))
    }
}

/// Drops the first `stale` values and puts `value` in front of the rest, without a branch:
/// the result is an 8-wide window over `[_, old values.., empty..]`.
#[inline(always)]
fn replace_top(side: &mut [i64; LEVELS], stale: usize, value: i64, remove: bool, empty: i64) {
    #[repr(C)]
    struct Parts(i64, [i64; LEVELS], [i64; LEVELS]);
    // Built in one piece, because filling 17 values and copying 8 over them stores twice.
    // SAFETY: both types are 17 consecutive `i64`.
    let mut window: [i64; 2 * LEVELS + 1] =
        unsafe { core::mem::transmute(Parts(value, *side, [empty; LEVELS])) };
    let stale = stale.min(LEVELS);
    window[stale] = value;
    let from = stale + remove as usize;
    side.copy_from_slice(&window[from..from + LEVELS]);
}

/// Mid price weighted by the opposite quantity; 0 when the total quantity is not positive.
///
/// The definition, `(bid_px * ask_qty + ask_px * bid_qty) / (bid_qty + ask_qty)`, needs a
/// 128-bit division, which is a library call. For an ordinary book it equals
/// `bid_px + spread * bid_qty / (bid_qty + ask_qty)`: one 64-bit division.
#[inline(always)]
pub fn compute_microprice(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) -> i64 {
    let spread = ask_px.wrapping_sub(bid_px);
    let none_negative = (bid_px | bid_qty | ask_px | ask_qty | spread) >= 0;
    let denom = (bid_qty as u64).wrapping_add(ask_qty as u64);
    let num = spread as u64 as u128 * bid_qty as u64 as u128;
    if none_negative && denom != 0 && num >> 64 == 0 {
        return bid_px + (num as u64 / denom) as i64;
    }
    microprice_i128(bid_px, bid_qty, ask_px, ask_qty)
}

/// The definition, for every input.
#[cold]
#[inline(never)]
#[optimize(size)]
pub fn microprice_i128(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) -> i64 {
    let denom = bid_qty as i128 + ask_qty as i128;
    if denom <= 0 {
        return 0;
    }
    let num = bid_px as i128 * ask_qty as i128 + ask_px as i128 * bid_qty as i128;
    (num / denom) as i64
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BookEvent {
    pub update_id: u64,
    pub bid_px: i64,
    pub ask_px: i64,
    pub microprice: i64,
}
const _: () = assert!(size_of::<BookEvent>() == 32);

impl BookEvent {
    #[inline(always)]
    pub fn fold_into(&self, mut acc: u64) -> u64 {
        acc = fold(acc, self.update_id);
        acc = fold(acc, self.bid_px as u64);
        acc = fold(acc, self.ask_px as u64);
        fold(acc, self.microprice as u64)
    }
}

/// Written by the producer only.
#[repr(C, align(128))]
struct ProducerSide {
    write_idx: AtomicUsize,
    cached_read: Cell<usize>,
}

/// Written by the consumer only.
#[repr(C, align(128))]
struct ConsumerSide {
    read_idx: AtomicUsize,
    cached_write: Cell<usize>,
}

#[repr(C, align(128))]
struct Slots<const CAP: usize>([UnsafeCell<MaybeUninit<BookEvent>>; CAP]);

/// Lock-free ring. The indices only grow; `index % CAP` selects the slot.
#[repr(C, align(128))]
pub struct SpscRing<const CAP: usize> {
    producer: ProducerSide,
    consumer: ConsumerSide,
    slots: Slots<CAP>,
}
const _: () = {
    type Ring = SpscRing<65_536>;
    assert!(offset_of!(Ring, consumer) - offset_of!(Ring, producer) >= 128);
    assert!(offset_of!(Ring, slots) - offset_of!(Ring, consumer) >= 128);
    assert!(align_of::<Ring>() == 128);
};

impl<const CAP: usize> SpscRing<CAP> {
    /// Allocates the ring directly on the heap.
    pub fn boxed() -> Box<Self> {
        const { assert!(CAP.is_power_of_two()) };
        // SAFETY: zero is a valid index, and the slots are `MaybeUninit`.
        unsafe { Box::<Self>::new_zeroed().assume_init() }
    }

    /// The only way to use the ring: one handle per side, so the borrow checker enforces
    /// the single-producer single-consumer contract.
    #[inline(always)]
    pub fn split(&mut self) -> (Producer<'_, CAP>, Consumer<'_, CAP>) {
        (Producer(self), Consumer(self))
    }

    #[inline(always)]
    fn slot(&self, idx: usize) -> *mut MaybeUninit<BookEvent> {
        self.slots.0[idx % CAP].get()
    }
}

pub struct Producer<'a, const CAP: usize>(&'a SpscRing<CAP>);
pub struct Consumer<'a, const CAP: usize>(&'a SpscRing<CAP>);

// SAFETY: a producer touches `write_idx`, `cached_read` and free slots; the consumer never
// writes these and only loads `write_idx` atomically.
unsafe impl<const CAP: usize> Send for Producer<'_, CAP> {}
// SAFETY: the mirror image: `read_idx`, `cached_write` and published slots.
unsafe impl<const CAP: usize> Send for Consumer<'_, CAP> {}

/// Makes everything done so far visible before the new index. A release store would be enough by
/// the memory model, but without the barrier the two-thread check read stale slots on GitHub's
/// arm64 runners (virtual machines on Neoverse N2 and V3). See docs/ARCHITECTURE.md.
#[inline(always)]
fn publish(index: &AtomicUsize, value: usize) {
    fence(Ordering::Release);
    index.store(value, Ordering::Release);
}

impl<const CAP: usize> Producer<'_, CAP> {
    /// Returns false when the ring is full.
    #[inline(always)]
    pub fn try_push(&mut self, event: BookEvent) -> bool {
        let side = &self.0.producer;
        let w = side.write_idx.load(Ordering::Relaxed);
        if w.wrapping_sub(side.cached_read.get()) == CAP {
            side.cached_read
                .set(self.0.consumer.read_idx.load(Ordering::Acquire));
            if w.wrapping_sub(side.cached_read.get()) == CAP {
                return false;
            }
        }
        // SAFETY: the slot is free: the consumer released it before `read_idx` moved past it.
        unsafe { (*self.0.slot(w)).write(event) };
        publish(&side.write_idx, w.wrapping_add(1));
        true
    }
}

impl<const CAP: usize> Consumer<'_, CAP> {
    /// Returns `None` when the ring is empty.
    #[inline(always)]
    pub fn try_pop(&mut self) -> Option<BookEvent> {
        let side = &self.0.consumer;
        let r = side.read_idx.load(Ordering::Relaxed);
        if r == side.cached_write.get() {
            side.cached_write
                .set(self.0.producer.write_idx.load(Ordering::Acquire));
            if r == side.cached_write.get() {
                return None;
            }
        }
        // SAFETY: the producer wrote the slot before it published `write_idx`.
        let event = unsafe { (*self.0.slot(r)).assume_init_read() };
        publish(&side.read_idx, r.wrapping_add(1));
        Some(event)
    }
}
