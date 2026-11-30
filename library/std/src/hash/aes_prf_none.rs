//! Targets without the AES path: every `RandomState` uses SipHash-1-3.
//!
//! `Secrets` and `Short` are uninhabited, so `DefaultHasher` keeps exactly the
//! layout of `SipHasher13` (the `Short` variant is absent) and its methods
//! have no mode check.

pub(super) enum Secrets {}

impl Secrets {
    pub(super) fn tweak(&self, _: u64, _: u64) -> (u64, u64) {
        match *self {}
    }
}

#[derive(Clone, Copy)]
pub(super) enum Short {}

impl Short {
    #[inline(always)]
    pub(super) fn new(secrets: &'static Secrets, _: u64, _: u64) -> Short {
        match *secrets {}
    }
    #[inline(always)]
    pub(super) fn try_push(&mut self, _: u128, _: usize) -> bool {
        match *self {}
    }
    #[inline(always)]
    pub(super) fn sip_keys(&self) -> (u64, u64) {
        match *self {}
    }
    #[inline(always)]
    pub(super) fn buffered(&self) -> ([u8; 16], usize) {
        match *self {}
    }
    #[inline(always)]
    pub(super) fn finish(&self) -> u64 {
        match *self {}
    }
}

#[cfg_attr(not(aes_prf_test_hooks), allow(dead_code))]
pub(super) const RAW_LEN: usize = 48;

#[inline(always)]
pub(super) fn secrets() -> Option<&'static Secrets> {
    None
}

#[inline(always)]
pub(super) fn secrets_or_init() -> Option<&'static Secrets> {
    None
}

#[inline(always)]
pub(super) fn mode_is_final() -> bool {
    true
}

#[cfg(aes_prf_test_hooks)]
pub(super) fn install_test_secrets(_: &[u8; RAW_LEN]) -> bool {
    false
}
