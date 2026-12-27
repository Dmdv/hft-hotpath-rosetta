//! Fixed-capacity containers: no heap, and no `memset` when they are created.

use core::mem::MaybeUninit;

/// Vector with inline storage, the shape of C++26 `std::inplace_vector`.
pub struct InplaceVec<T, const N: usize> {
    len: usize,
    buf: [MaybeUninit<T>; N],
}

impl<T, const N: usize> InplaceVec<T, N> {
    /// Writes the length only; the `N` slots stay uninitialized.
    #[inline(always)]
    pub const fn new() -> Self {
        Self {
            len: 0,
            buf: [const { MaybeUninit::uninit() }; N],
        }
    }

    #[inline(always)]
    pub const fn len(&self) -> usize {
        self.len
    }

    #[inline(always)]
    pub fn push(&mut self, value: T) -> Result<(), T> {
        if self.len == N {
            return Err(value);
        }
        // SAFETY: `len < N` was checked above.
        unsafe { self.push_unchecked(value) };
        Ok(())
    }

    /// # Safety
    /// `self.len() < N`.
    #[inline(always)]
    pub unsafe fn push_unchecked(&mut self, value: T) {
        debug_assert!(self.len < N);
        // SAFETY: the caller guarantees that slot `len` exists.
        unsafe { self.buf.get_unchecked_mut(self.len) }.write(value);
        self.len += 1;
    }

    pub fn pop(&mut self) -> Option<T> {
        self.len = self.len.checked_sub(1)?;
        // SAFETY: the slot was initialized, and `len` no longer covers it.
        Some(unsafe { self.buf[self.len].assume_init_read() })
    }

    pub fn clear(&mut self) {
        while self.pop().is_some() {}
    }

    #[inline(always)]
    pub fn as_slice(&self) -> &[T] {
        // SAFETY: slots `0..len` are initialized and `MaybeUninit<T>` has the layout of `T`.
        unsafe { core::slice::from_raw_parts(self.buf.as_ptr().cast(), self.len) }
    }
}

impl<T, const N: usize> Drop for InplaceVec<T, N> {
    #[inline(always)]
    fn drop(&mut self) {
        if core::mem::needs_drop::<T>() {
            self.clear();
        }
    }
}

/// Pool of up to 64 objects with stable slots, the idea behind C++26 `std::hive`.
/// Insert and erase are O(1) and never move another element.
pub struct FixedHive<T, const CAP: usize> {
    free: u64,
    slots: [MaybeUninit<T>; CAP],
}

impl<T, const CAP: usize> FixedHive<T, CAP> {
    const ALL_FREE: u64 = {
        assert!(CAP >= 1 && CAP <= 64);
        u64::MAX >> (64 - CAP)
    };

    pub const fn new() -> Self {
        Self {
            free: Self::ALL_FREE,
            slots: [const { MaybeUninit::uninit() }; CAP],
        }
    }

    pub const fn len(&self) -> usize {
        CAP - self.free.count_ones() as usize
    }

    /// Takes the lowest free slot and returns its handle.
    pub fn insert(&mut self, value: T) -> Result<usize, T> {
        if self.free == 0 {
            return Err(value);
        }
        let slot = self.free.trailing_zeros() as usize;
        self.free &= self.free - 1;
        self.slots[slot].write(value);
        Ok(slot)
    }

    const fn is_live(&self, slot: usize) -> bool {
        slot < CAP && self.free & (1 << slot) == 0
    }

    pub fn get(&self, slot: usize) -> Option<&T> {
        // SAFETY: a live slot was written by `insert` and not erased since.
        self.is_live(slot)
            .then(|| unsafe { self.slots[slot].assume_init_ref() })
    }

    pub fn erase(&mut self, slot: usize) -> Option<T> {
        if !self.is_live(slot) {
            return None;
        }
        self.free |= 1 << slot;
        // SAFETY: the slot was live, and the mask now marks it free.
        Some(unsafe { self.slots[slot].assume_init_read() })
    }
}

impl<T, const CAP: usize> Drop for FixedHive<T, CAP> {
    fn drop(&mut self) {
        for slot in 0..CAP {
            drop(self.erase(slot));
        }
    }
}
