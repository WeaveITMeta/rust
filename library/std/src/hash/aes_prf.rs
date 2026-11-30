//! Process-wide secrets and the AES-128 primitive behind the default hasher.
//!
//! # Construction
//!
//! The message `M` is the byte stream written to the hasher (exactly what
//! SipHash-1-3 sees). The process holds three secrets drawn from the same OS
//! source as SipHash keys (`hashmap_random_keys`): an AES-128 key `K`, a
//! separate AES-128 key `K_T` used only to make per-map tweaks, and a 16-byte
//! domain tweak `T16`. Each `RandomState` holds a 16-byte per-map key
//! `T = AES_{K_T}(ctr || tid)`, where `ctr` is a per-thread counter and `tid`
//! the `ThreadId` (both little-endian `u64`), so no two maps in a process get
//! the same `T`. With `X` read as a little-endian 128-bit block and `low64`
//! the first eight output bytes as a little-endian `u64`:
//!
//! * `len(M) <= 15`: `X = M || 0* || len(M)` (zero-padded to 15 bytes, the
//!   length in byte 15); hash = `low64(AES_K(X ^ T))`.
//! * `len(M) == 16`: hash = `low64(AES_K(M ^ T ^ T16))`.
//! * `len(M) >= 17`: SipHash-1-3 keyed with `T` (k0 = bytes 0..8, k1 = bytes
//!   8..16, little-endian).
//!
//! Within each length class the encoding is collision-free, and across the
//! 16-byte boundary two encodings collide only if `T16` is guessed (the
//! encodings are 2^-128-almost-universal there), so for keys of at most 16
//! hashed bytes the hash is AES-128 (a PRP) on distinct inputs. Without AES
//! support (detected once per process), on targets without a real entropy
//! source, or when the AES self-test fails, every `RandomState` uses
//! SipHash-1-3 exactly as before.
//!
//! # Initialisation
//!
//! The secrets are created lazily by the first `RandomState::new` in the
//! process and published lock-free: each initialising thread builds a
//! complete `Secrets` in a slot of its own and then races to publish a
//! pointer to it with one compare-exchange. No thread waits for another
//! (unless more than `SLOTS.len()` threads initialise at the same moment), so
//! there is no lock in any path, nothing to deadlock in a forked child, and a
//! re-entrant call from inside the OS RNG would simply initialise again. The
//! hash path itself never allocates, never touches TLS and never blocks: it
//! is one `Acquire` load of the published pointer.
#![cfg_attr(target_feature = "aes", allow(unused_unsafe))]

use crate::arch::x86_64::*;
use crate::cell::UnsafeCell;
use crate::mem::MaybeUninit;
use crate::sync::atomic::{AtomicBool, AtomicPtr, AtomicUsize, Ordering};
use crate::sys::random::hashmap_random_keys;

/// Process-wide secrets. Invariant: a `Secrets` value exists only if AES
/// support was detected at run time and the known-answer test passed. That
/// is what makes calling the `#[target_feature(enable = "aes")]` functions
/// below sound.
#[derive(Clone, Copy)]
pub(super) struct Secrets {
    rk: [__m128i; 11],
    rkt: [__m128i; 11],
    t16: u128,
}

#[inline]
fn aes_available() -> bool {
    if cfg!(aes_prf_force_fallback) {
        return false;
    }
    crate::arch::is_x86_feature_detected!("aes")
}

#[target_feature(enable = "aes")]
#[inline]
fn to_m(x: u128) -> __m128i {
    _mm_set_epi64x((x >> 64) as i64, x as i64)
}

#[target_feature(enable = "aes")]
#[inline]
fn from_m(v: __m128i) -> u128 {
    let lo = _mm_cvtsi128_si64(v) as u64;
    let hi = _mm_cvtsi128_si64(_mm_unpackhi_epi64(v, v)) as u64;
    lo as u128 | (hi as u128) << 64
}

/// AES-128 key expansion (FIPS-197 section 5.2) with AESKEYGENASSIST.
#[target_feature(enable = "aes")]
fn expand(key: u128) -> [__m128i; 11] {
    macro_rules! step {
        ($k:expr, $rcon:expr) => {{
            let mut k = $k;
            let t = _mm_shuffle_epi32::<0xff>(_mm_aeskeygenassist_si128::<$rcon>(k));
            k = _mm_xor_si128(k, _mm_slli_si128::<4>(k));
            k = _mm_xor_si128(k, _mm_slli_si128::<4>(k));
            k = _mm_xor_si128(k, _mm_slli_si128::<4>(k));
            _mm_xor_si128(k, t)
        }};
    }
    let k0 = to_m(key);
    let k1 = step!(k0, 0x01);
    let k2 = step!(k1, 0x02);
    let k3 = step!(k2, 0x04);
    let k4 = step!(k3, 0x08);
    let k5 = step!(k4, 0x10);
    let k6 = step!(k5, 0x20);
    let k7 = step!(k6, 0x40);
    let k8 = step!(k7, 0x80);
    let k9 = step!(k8, 0x1b);
    let k10 = step!(k9, 0x36);
    [k0, k1, k2, k3, k4, k5, k6, k7, k8, k9, k10]
}

/// Full 10-round AES-128 encryption of one block.
#[target_feature(enable = "aes")]
#[inline]
fn encrypt(rk: &[__m128i; 11], x: __m128i) -> __m128i {
    let mut x = _mm_xor_si128(x, rk[0]);
    for r in &rk[1..10] {
        x = _mm_aesenc_si128(x, *r);
    }
    _mm_aesenclast_si128(x, rk[10])
}

/// Low 64 bits of `AES_K(lo | hi << 64)`. Takes and returns plain integers so
/// that, when this cannot be inlined (AES only detected at run time), the
/// call passes everything in registers.
#[target_feature(enable = "aes")]
#[inline]
fn encrypt_lo(rk: &[__m128i; 11], lo: u64, hi: u64) -> u64 {
    _mm_cvtsi128_si64(encrypt(rk, _mm_set_epi64x(hi as i64, lo as i64))) as u64
}

#[target_feature(enable = "aes")]
fn encrypt_full(rk: &[__m128i; 11], x: u128) -> u128 {
    from_m(encrypt(rk, to_m(x)))
}

/// FIPS-197 appendix C.1 known-answer test.
#[target_feature(enable = "aes")]
fn self_test() -> bool {
    let key = u128::from_le_bytes([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]);
    let pt = u128::from_le_bytes([
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee,
        0xff,
    ]);
    let want = u128::from_le_bytes([
        0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5,
        0x5a,
    ]);
    encrypt_full(&expand(key), pt) == want
}

/// Length of the raw secret material: `K`, then `K_T`, then `T16`.
pub(super) const RAW_LEN: usize = 48;

impl Secrets {
    /// `None` if AES is unavailable or fails the known-answer test.
    fn from_raw(raw: &[u8; RAW_LEN]) -> Option<Secrets> {
        if !aes_available() {
            return None;
        }
        let rd = |at: usize| u128::from_le_bytes(raw[at..at + 16].try_into().unwrap());
        // SAFETY: AES support was detected just above.
        unsafe {
            if !self_test() {
                return None;
            }
            Some(Secrets { rk: expand(rd(0)), rkt: expand(rd(16)), t16: rd(32) })
        }
    }

    #[inline(always)]
    pub(super) fn t16(&self) -> u128 {
        self.t16
    }

    /// `low64(AES_K(x))`.
    #[inline(always)]
    pub(super) fn prf_lo(&self, x: u128) -> u64 {
        // SAFETY: a `Secrets` exists only if AES support was detected.
        unsafe { encrypt_lo(&self.rk, x as u64, (x >> 64) as u64) }
    }

    /// The per-map key `AES_{K_T}(ctr | tid << 64)`, as `(k0, k1)`.
    pub(super) fn tweak(&self, tid: u64, ctr: u64) -> (u64, u64) {
        // SAFETY: a `Secrets` exists only if AES support was detected.
        let t = unsafe { encrypt_full(&self.rkt, ctr as u128 | (tid as u128) << 64) };
        (t as u64, (t >> 64) as u64)
    }
}

struct Slot(UnsafeCell<MaybeUninit<Secrets>>);

// SAFETY: each slot is written by exactly one thread, the one that claimed its
// index from `NEXT`, before a pointer to it is published; after publication
// it is only read, and it is never written again.
unsafe impl Sync for Slot {}

const EMPTY: Slot = Slot(UnsafeCell::new(MaybeUninit::uninit()));
static SLOTS: [Slot; 4] = [EMPTY, EMPTY, EMPTY, EMPTY];
static NEXT: AtomicUsize = AtomicUsize::new(0);
static PUBLISHED: AtomicPtr<Secrets> = AtomicPtr::new(crate::ptr::null_mut());
/// Set if the known-answer test ever failed, so that later `RandomState`s do
/// not repeat the attempt. The decision is the same every time: the test is
/// deterministic.
static DISABLED: AtomicBool = AtomicBool::new(false);

/// The published secrets, or `None` while none exist (no AES support, or no
/// `RandomState` created yet).
#[inline(always)]
pub(super) fn secrets() -> Option<&'static Secrets> {
    let p = PUBLISHED.load(Ordering::Acquire);
    // SAFETY: a non-null pointer was published with `Release` ordering after
    // the slot it points to was fully written, and that slot is never written
    // again, so it is valid for reads for the rest of the process.
    if p.is_null() { None } else { Some(unsafe { &*p }) }
}

/// Publishes `s` unless another thread published first. `Ok` if `s` itself
/// was published, `Err` with the winner otherwise.
fn publish(s: Secrets) -> Result<&'static Secrets, &'static Secrets> {
    let i = NEXT.fetch_add(1, Ordering::Relaxed);
    let Some(slot) = SLOTS.get(i) else {
        // More concurrent initialisers than slots: one of the slot owners is
        // about to publish, which needs no further help from anyone.
        loop {
            if let Some(w) = secrets() {
                return Err(w);
            }
            crate::hint::spin_loop();
        }
    };
    let slot = slot.0.get();
    // SAFETY: `fetch_add` handed index `i` to this call only, and nothing
    // reads the slot before the pointer to it is published below.
    unsafe { (*slot).write(s) };
    match PUBLISHED.compare_exchange(
        crate::ptr::null_mut(),
        slot.cast(),
        Ordering::AcqRel,
        Ordering::Acquire,
    ) {
        // SAFETY: the slot was fully written above and is never written again.
        Ok(_) => Ok(unsafe { &*slot.cast::<Secrets>() }),
        // SAFETY: see `secrets`.
        Err(p) => Err(unsafe { &*p }),
    }
}

/// Returns the secrets, creating them if this is the first call in the
/// process. `None` means this process uses SipHash-1-3 for every map.
#[inline]
pub(super) fn secrets_or_init() -> Option<&'static Secrets> {
    secrets().or_else(init)
}

#[cold]
fn init() -> Option<&'static Secrets> {
    if !aes_available() || DISABLED.load(Ordering::Relaxed) {
        return None;
    }
    let mut raw = [0u8; RAW_LEN];
    for chunk in raw.chunks_exact_mut(16) {
        let (a, b) = hashmap_random_keys();
        chunk[..8].copy_from_slice(&a.to_le_bytes());
        chunk[8..].copy_from_slice(&b.to_le_bytes());
    }
    match Secrets::from_raw(&raw) {
        Some(s) => Some(publish(s).unwrap_or_else(|w| w)),
        None => {
            DISABLED.store(true, Ordering::Relaxed);
            None
        }
    }
}

/// Test hook: install known secrets before any `RandomState` exists.
#[cfg(aes_prf_test_hooks)]
pub(super) fn install_test_secrets(raw: &[u8; RAW_LEN]) -> bool {
    secrets().is_none() && Secrets::from_raw(raw).is_some_and(|s| publish(s).is_ok())
}
