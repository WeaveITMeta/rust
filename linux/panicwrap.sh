#!/bin/sh
# RUSTC_WRAPPER: compile the panic_abort crate with -C panic=abort, as bootstrap does; everything else unchanged.
case " $* " in
  *" --crate-name panic_abort "*) exec "$@" -C panic=abort ;;
esac
exec "$@"
