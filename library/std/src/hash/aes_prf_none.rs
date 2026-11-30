//! Targets without the AES path: every `RandomState` uses SipHash-1-3.

/// Uninhabited: no secrets ever exist on these targets.
pub(super) enum Secrets {}

impl Secrets {
    pub(super) fn t16(&self) -> u128 {
        match *self {}
    }
    pub(super) fn prf_lo(&self, _: u128) -> u64 {
        match *self {}
    }
    pub(super) fn tweak(&self, _: u64, _: u64) -> (u64, u64) {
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

#[cfg(aes_prf_test_hooks)]
pub(super) fn install_test_secrets(_: &[u8; RAW_LEN]) -> bool {
    false
}
