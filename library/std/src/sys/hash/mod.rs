//! Platform split for the AES path of the default hasher (`crate::hash::random`).

cfg_select! {
    // The AES path needs x86-64 (x32 included) with AES-NI detected at run
    // time, CPUID (not available inside SGX enclaves) and a real entropy source
    // (l4re derives its keys from addresses).
    all(target_arch = "x86_64", not(any(target_os = "l4re", target_env = "sgx"))) => {
        mod aes_prf;
        pub(crate) use aes_prf::*;
    }
    _ => {
        mod aes_prf_none;
        pub(crate) use aes_prf_none::*;
    }
}
