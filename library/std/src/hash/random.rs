//! This module exists to isolate [`RandomState`] and [`DefaultHasher`] outside of the
//! [`collections`] module without actually publicly exporting them, so that parts of that
//! implementation can more easily be moved to the [`alloc`] crate.
//!
//! Although its items are public and contain stability attributes, they can't actually be accessed
//! outside this crate.
//!
//! [`collections`]: crate::collections

use super::{BuildHasher, Hash, Hasher, SipHasher13};
use crate::cell::Cell;
use crate::fmt;
use crate::sys::hash::{self as aes_prf, Short};
use crate::sys::random::hashmap_random_keys;

/// `RandomState` is the default state for [`HashMap`] types.
///
/// A particular instance `RandomState` will create the same instances of
/// [`Hasher`], but the hashers created by two different `RandomState`
/// instances are unlikely to produce the same result for the same values.
///
/// The hashing algorithm is not specified and may change. Currently, on
/// x86-64 CPUs with AES instructions, keys of at most 16 hashed bytes are
/// hashed with the AES-128 block cipher under a process-wide secret key and a
/// secret per-map key, and longer keys with SipHash-1-3 under the per-map
/// key; elsewhere every key is hashed with SipHash-1-3.
///
/// [`HashMap`]: crate::collections::HashMap
///
/// # Examples
///
/// ```
/// use std::collections::HashMap;
/// use std::hash::RandomState;
///
/// let s = RandomState::new();
/// let mut map = HashMap::with_hasher(s);
/// map.insert(1, 2);
/// ```
// Invariant: every `RandomState` is created after this process's hashing
// mode is final (secrets published, or SipHash-1-3 forever), because every
// constructor goes through `aes_prf::secrets_or_init` first. `build_hasher`
// and `hash_one` re-read the published pointer each time; by the invariant
// they always see the same answer for a given process, so one `RandomState`
// never hashes in two modes.
#[stable(feature = "hashmap_build_hasher", since = "1.7.0")]
#[derive(Clone)]
pub struct RandomState {
    k0: u64,
    k1: u64,
}

impl RandomState {
    /// Constructs a new `RandomState` that is initialized with random keys.
    ///
    /// # Examples
    ///
    /// ```
    /// use std::hash::RandomState;
    ///
    /// let s = RandomState::new();
    /// ```
    #[inline]
    #[allow(deprecated)]
    // rand
    #[must_use]
    #[stable(feature = "hashmap_build_hasher", since = "1.7.0")]
    pub fn new() -> RandomState {
        if let Some(s) = aes_prf::secrets_or_init() {
            // A fresh, unpredictable per-map key that does not repeat within
            // the process: AES under a key of its own over (per-thread
            // counter, thread id). Unlike `k0 + 1` below, consecutive maps are
            // unrelated. (After `fork`, parent and child continue the same
            // sequence, exactly as they did with `k0 + 1`.)
            thread_local!(static COUNTER: Cell<u64> = const { Cell::new(0) });
            let ctr = COUNTER.with(|c| {
                let v = c.get();
                c.set(v.wrapping_add(1));
                v
            });
            let (k0, k1) = s.tweak(crate::thread::current_id().as_u64().get(), ctr);
            return RandomState { k0, k1 };
        }

        // Historically this function did not cache keys from the OS and instead
        // simply always called `rand::thread_rng().gen()` twice. In #31356 it
        // was discovered, however, that because we re-seed the thread-local RNG
        // from the OS periodically that this can cause excessive slowdown when
        // many hash maps are created on a thread. To solve this performance
        // trap we cache the first set of randomly generated keys per-thread.
        //
        // Later in #36481 it was discovered that exposing a deterministic
        // iteration order allows a form of DOS attack. To counter that we
        // increment one of the seeds on every RandomState creation, giving
        // every corresponding HashMap a different iteration order.
        thread_local!(static KEYS: Cell<(u64, u64)> = {
            Cell::new(hashmap_random_keys())
        });

        KEYS.with(|keys| {
            let (k0, k1) = keys.get();
            keys.set((k0.wrapping_add(1), k1));
            RandomState { k0, k1 }
        })
    }
}

impl RandomState {
    /// Test hook: a `RandomState` with the given per-map key.
    #[cfg(aes_prf_test_hooks)]
    #[doc(hidden)]
    #[unstable(feature = "aes_prf_test_hooks", issue = "none")]
    pub fn __from_raw_keys(k0: u64, k1: u64) -> RandomState {
        // Keep the invariant on `RandomState`: settle the mode first.
        let _ = aes_prf::secrets_or_init();
        RandomState { k0, k1 }
    }

    /// Test hook: this `RandomState`'s per-map key.
    #[cfg(aes_prf_test_hooks)]
    #[doc(hidden)]
    #[unstable(feature = "aes_prf_test_hooks", issue = "none")]
    pub fn __raw_keys(&self) -> (u64, u64) {
        (self.k0, self.k1)
    }
}

/// Test hook: installs known process-wide secrets (48 bytes: `K`, `K_T`,
/// `T16`). Succeeds only before the first `RandomState` of the process and
/// only if the AES path is available.
#[cfg(aes_prf_test_hooks)]
#[doc(hidden)]
#[unstable(feature = "aes_prf_test_hooks", issue = "none")]
pub fn __aes_prf_install_test_secrets(raw: &[u8; 48]) -> bool {
    aes_prf::install_test_secrets(raw)
}

/// Test hook: whether this process hashes with the AES path.
#[cfg(aes_prf_test_hooks)]
#[doc(hidden)]
#[unstable(feature = "aes_prf_test_hooks", issue = "none")]
pub fn __aes_prf_active() -> bool {
    aes_prf::secrets().is_some()
}

#[stable(feature = "hashmap_build_hasher", since = "1.7.0")]
impl BuildHasher for RandomState {
    type Hasher = DefaultHasher;
    // On targets without the AES path `Short` is uninhabited and the `Some`
    // arms below are unreachable.
    #[cfg_attr(
        not(all(target_arch = "x86_64", not(any(target_os = "l4re", target_env = "sgx")))),
        allow(unreachable_code)
    )]
    #[inline]
    fn build_hasher(&self) -> DefaultHasher {
        debug_assert!(
            aes_prf::mode_is_final(),
            "RandomState created before the hashing mode was final"
        );
        match aes_prf::secrets() {
            Some(s) => DefaultHasher(Inner::Short(Short::new(s, self.k0, self.k1))),
            None => DefaultHasher(Inner::Sip(SipHasher13::new_with_keys(self.k0, self.k1))),
        }
    }

    // On targets without the AES path `Short` is uninhabited and the `Some`
    // arms below are unreachable.
    #[cfg_attr(
        not(all(target_arch = "x86_64", not(any(target_os = "l4re", target_env = "sgx")))),
        allow(unreachable_code)
    )]
    #[inline]
    fn hash_one<T: Hash>(&self, x: T) -> u64 {
        // Same result as the provided method (build_hasher, hash, finish).
        // Each arm hashes through a hasher type of its own, so `T::hash` is
        // instantiated once per mode and the AES arm starts from a statically
        // known empty state instead of a run-time mode tag.
        debug_assert!(
            aes_prf::mode_is_final(),
            "RandomState created before the hashing mode was final"
        );
        match aes_prf::secrets() {
            Some(s) => {
                let mut h = AesFirst(Inner::Short(Short::new(s, self.k0, self.k1)));
                x.hash(&mut h);
                h.0.finish_short_first()
            }
            None => sip_hash_one(self.k0, self.k1, x),
        }
    }
}

/// The SipHash-1-3 arm of `RandomState::hash_one`. Where the AES path exists
/// this arm only runs on CPUs without AES, so it is kept out of line there:
/// inlined, it would make every `hash_one` too large to inline into the
/// caller's map operations. Elsewhere it is the only arm and stays inlinable.
#[cfg_attr(
    all(target_arch = "x86_64", not(any(target_os = "l4re", target_env = "sgx"))),
    inline(never)
)]
#[cfg_attr(
    not(all(target_arch = "x86_64", not(any(target_os = "l4re", target_env = "sgx")))),
    inline
)]
fn sip_hash_one<T: Hash>(k0: u64, k1: u64, x: T) -> u64 {
    let mut h = SipOnly(SipHasher13::new_with_keys(k0, k1));
    x.hash(&mut h);
    h.0.finish()
}

/// The default [`Hasher`] used by [`RandomState`].
///
/// The internal algorithm is not specified, and so it and its hashes should
/// not be relied upon over releases.
#[derive(Clone)]
#[stable(feature = "hashmap_build_hasher", since = "1.7.0")]
pub struct DefaultHasher(Inner);

/// The hashing mode. `DefaultHasher::new()`, and every hasher on a CPU
/// without AES, is `Sip`. A hasher from an AES-mode `RandomState` starts as
/// `Short` and becomes `Sip` (keyed with the map's key, after replaying the
/// bytes so far) once more than 16 bytes have been written. On targets
/// without the AES path `Short` is uninhabited, so the variant is absent:
/// `DefaultHasher` has `SipHasher13`'s layout and no mode check.
#[derive(Clone)]
enum Inner {
    Sip(SipHasher13),
    Short(Short),
}

/// Little-endian load of `b.len() <= 16` bytes without reading outside `b`.
#[inline(always)]
fn load_le(b: &[u8]) -> u128 {
    let n = b.len();
    if n >= 8 {
        let lo = u64::from_le_bytes(b[..8].try_into().unwrap());
        let hi = u64::from_le_bytes(b[n - 8..].try_into().unwrap());
        // Overlapping bytes are equal and land in the same position.
        lo as u128 | (hi as u128) << (8 * (n - 8))
    } else if n >= 4 {
        let lo = u32::from_le_bytes(b[..4].try_into().unwrap());
        let hi = u32::from_le_bytes(b[n - 4..].try_into().unwrap());
        (lo as u64 | (hi as u64) << (8 * (n - 4))) as u128
    } else if n > 0 {
        (b[0] as u64 | (b[n / 2] as u64) << (8 * (n / 2)) | (b[n - 1] as u64) << (8 * (n - 1)))
            as u128
    } else {
        0
    }
}

impl Inner {
    /// Appends `bytes`, of which there are `n`. `v` computes them
    /// little-endian (zero above byte `n`); it is only called while the total
    /// stays at most 16 bytes.
    ///
    /// `DefaultHasher`'s path: the SipHash arm stays inlinable, since that is
    /// where `DefaultHasher::new()` and every hasher on a CPU without AES
    /// spend their time.
    #[inline(always)]
    fn push(&mut self, n: usize, bytes: &[u8], v: impl FnOnce() -> u128) {
        match self {
            Inner::Sip(h) => h.write(bytes),
            Inner::Short(s) => {
                if n > 16 || !s.try_push(v(), n) {
                    self.spill(bytes);
                }
            }
        }
    }

    /// The same as `push`, for `AesFirst` (the AES arm of
    /// `RandomState::hash_one`): only the short-key append is inline, and
    /// everything else (the switch to SipHash-1-3 and writes after it) is one
    /// out-of-line call. That keeps each `write_*` a few instructions, so it
    /// inlines into `hash_one` in the caller's crate whatever the caller's LTO
    /// and codegen-unit settings, and for keys of at most 16 bytes the call
    /// folds away once the state is known to be empty.
    #[inline(always)]
    fn push_short_first(&mut self, n: usize, bytes: &[u8], v: impl FnOnce() -> u128) {
        if let Inner::Short(s) = self {
            if n <= 16 && s.try_push(v(), n) {
                return;
            }
        }
        self.push_slow(bytes);
    }

    /// `push_short_first` once the message has more than 16 bytes, out of
    /// line.
    #[inline(never)]
    fn push_slow(&mut self, bytes: &[u8]) {
        match self {
            Inner::Sip(h) => h.write(bytes),
            Inner::Short(_) => self.spill(bytes),
        }
    }

    /// The message outgrew 16 bytes: switch to SipHash-1-3 keyed with the
    /// map's key, replay the bytes so far, then append `bytes`. Once per
    /// message at most, and never for keys of at most 16 bytes, so it is kept
    /// out of the inlined write paths.
    #[cold]
    #[inline(never)]
    fn spill(&mut self, bytes: &[u8]) {
        let Inner::Short(s) = *self else { unreachable!() };
        let (k0, k1) = s.sip_keys();
        let (buf, len) = s.buffered();
        *self = Inner::Sip(SipHasher13::new_with_keys(k0, k1));
        let Inner::Sip(h) = self else { unreachable!() };
        if len > 0 {
            h.write(&buf[..len]);
        }
        h.write(bytes);
    }

    #[inline(always)]
    fn finish(&self) -> u64 {
        match self {
            Inner::Sip(h) => h.finish(),
            Inner::Short(s) => s.finish(),
        }
    }

    /// `finish` for `AesFirst`: the AES finish inline, SipHash-1-3's (only
    /// reached after a spill) out of line.
    #[inline(always)]
    fn finish_short_first(&self) -> u64 {
        match self {
            Inner::Short(s) => s.finish(),
            Inner::Sip(_) => self.finish_slow(),
        }
    }

    #[inline(never)]
    fn finish_slow(&self) -> u64 {
        self.finish()
    }
}

// Integer writes feed native-endian bytes. Those equal the little-endian
// packing `Short` uses because the AES path only exists on x86-64.
macro_rules! impl_hasher {
    ($(#[$attr:meta])* $ty:ident, $push:ident, $finish:ident) => {
        $(#[$attr])*
        impl Hasher for $ty {
            #[inline]
            fn write(&mut self, msg: &[u8]) {
                self.0.$push(msg.len(), msg, || load_le(msg))
            }
            #[inline]
            fn write_u8(&mut self, i: u8) {
                self.0.$push(1, &i.to_ne_bytes(), || i as u128)
            }
            #[inline]
            fn write_u16(&mut self, i: u16) {
                self.0.$push(2, &i.to_ne_bytes(), || i as u128)
            }
            #[inline]
            fn write_u32(&mut self, i: u32) {
                self.0.$push(4, &i.to_ne_bytes(), || i as u128)
            }
            #[inline]
            fn write_u64(&mut self, i: u64) {
                self.0.$push(8, &i.to_ne_bytes(), || i as u128)
            }
            #[inline]
            fn write_u128(&mut self, i: u128) {
                self.0.$push(16, &i.to_ne_bytes(), || i)
            }
            #[inline]
            fn write_usize(&mut self, i: usize) {
                self.0.$push(size_of::<usize>(), &i.to_ne_bytes(), || i as u128)
            }
            #[inline]
            fn write_length_prefix(&mut self, len: usize) {
                self.write_usize(len)
            }
            #[inline]
            fn write_str(&mut self, s: &str) {
                // The byte stream SipHash-1-3 sees for a `str`.
                self.write(s.as_bytes());
                self.write_u8(0xFF);
            }
            #[inline]
            fn finish(&self) -> u64 {
                self.0.$finish()
            }
        }
    };
}

impl_hasher!(
    #[stable(feature = "hashmap_default_hasher", since = "1.13.0")]
    DefaultHasher,
    push,
    finish
);

/// `Inner` under another type, for the AES arm of `RandomState::hash_one`.
struct AesFirst(Inner);
impl_hasher!(AesFirst, push_short_first, finish_short_first);

/// Exactly the forwarding `DefaultHasher` did before the AES path existed,
/// for the SipHash arm of `RandomState::hash_one`.
struct SipOnly(SipHasher13);

impl Hasher for SipOnly {
    #[inline]
    fn write(&mut self, msg: &[u8]) {
        self.0.write(msg)
    }

    #[inline]
    fn write_str(&mut self, s: &str) {
        self.0.write_str(s);
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.0.finish()
    }
}

impl DefaultHasher {
    /// Creates a new `DefaultHasher`.
    ///
    /// This hasher is not guaranteed to be the same as all other
    /// `DefaultHasher` instances, but is the same as all other `DefaultHasher`
    /// instances created through `new` or `default`.
    #[stable(feature = "hashmap_default_hasher", since = "1.13.0")]
    #[inline]
    #[rustc_const_unstable(feature = "const_default", issue = "143894")]
    #[must_use]
    pub const fn new() -> DefaultHasher {
        DefaultHasher(Inner::Sip(SipHasher13::new_with_keys(0, 0)))
    }
}

#[stable(feature = "hashmap_default_hasher", since = "1.13.0")]
#[rustc_const_unstable(feature = "const_default", issue = "143894")]
const impl Default for DefaultHasher {
    /// Creates a new `DefaultHasher` using [`new`].
    /// See its documentation for more.
    ///
    /// [`new`]: DefaultHasher::new
    #[inline]
    fn default() -> DefaultHasher {
        DefaultHasher::new()
    }
}

#[stable(feature = "std_debug", since = "1.16.0")]
impl fmt::Debug for DefaultHasher {
    /// Prints no state: the state can include the map's secret key.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DefaultHasher").finish_non_exhaustive()
    }
}

#[stable(feature = "hashmap_build_hasher", since = "1.7.0")]
impl Default for RandomState {
    /// Constructs a new `RandomState`.
    #[inline]
    fn default() -> RandomState {
        RandomState::new()
    }
}

#[stable(feature = "std_debug", since = "1.16.0")]
impl fmt::Debug for RandomState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RandomState").finish_non_exhaustive()
    }
}
