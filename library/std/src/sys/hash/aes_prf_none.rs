//! Targets without the AES path: every `RandomState` uses SipHash-1-3.
//!
//! `Secrets` and `Short` are uninhabited, so `DefaultHasher` keeps exactly the
//! layout of `SipHasher13` (the `Short` variant is absent) and its methods
//! have no mode check.

use crate::hash::{DefaultHasher, SipHasher13};

const _: () = assert!(
    size_of::<DefaultHasher>() == size_of::<SipHasher13>()
        && align_of::<DefaultHasher>() == align_of::<SipHasher13>()
);

pub(crate) enum Secrets {}

impl Secrets {
    pub(crate) fn tweak(&self, _: u64, _: u64) -> (u64, u64) {
        match *self {}
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Short {}

impl Short {
    #[inline(always)]
    pub(crate) fn new(secrets: &'static Secrets, _: u64, _: u64) -> Short {
        match *secrets {}
    }
    #[inline(always)]
    pub(crate) fn try_push(&mut self, _: u128, _: usize) -> bool {
        match *self {}
    }
    #[inline(always)]
    pub(crate) fn sip_keys(&self) -> (u64, u64) {
        match *self {}
    }
    #[inline(always)]
    pub(crate) fn buffered(&self) -> ([u8; 16], usize) {
        match *self {}
    }
    #[inline(always)]
    pub(crate) fn finish(&self) -> u64 {
        match *self {}
    }
}

#[cfg_attr(not(aes_prf_test_hooks), allow(dead_code))]
pub(crate) const RAW_LEN: usize = 48;

#[inline(always)]
pub(crate) fn secrets() -> Option<&'static Secrets> {
    None
}

#[inline(always)]
pub(crate) fn secrets_or_init() -> Option<&'static Secrets> {
    None
}

#[inline(always)]
pub(crate) fn mode_is_final() -> bool {
    true
}

#[cfg(aes_prf_test_hooks)]
pub(crate) fn install_test_secrets(_: &[u8; RAW_LEN]) -> bool {
    false
}
