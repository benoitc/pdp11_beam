# The 2.11BSD disk image is someone else's build, under the Caldera and BSD
# licences beside it: it is downloaded and checked, never committed. The
# emulator module, priv/pdp11.wasm, is built from SIMH by `make wasm' and is
# committed, so that running needs no C toolchain.

DISK_SET = 211bsd_rpset.tgz
DISK_URL = http://www.retro11.de/data/oc_w11/oskits/$(DISK_SET)
DISK_SHA256 = 91737bebeb6c3c909b3b09b94741bf5b6d3042976902100d3a7d60511eb2f6f7
DISK = priv/disks/211bsd_rp.dsk

.PHONY: all fetch reset-disk unit wasm ref test clean distclean

all:
	rebar3 compile

# The disk image, about 36 MB to download and 174 MB on disk.
fetch: $(DISK)

priv/disks/$(DISK_SET):
	mkdir -p priv/disks
	curl -fsSL -o $@.part $(DISK_URL)
	echo "$(DISK_SHA256)  $@.part" | shasum -a 256 -c -
	mv $@.part $@

$(DISK): priv/disks/$(DISK_SET)
	tar -xzf $< -C priv/disks
	touch $@

# Put the disk back as it was downloaded.
reset-disk: priv/disks/$(DISK_SET)
	tar -xzf $< -C priv/disks
	touch $(DISK)

# The emulator's compiled code, built ahead of time. Optional: without it
# erlang_wasm compiles in the background what the machine has run.
unit: all
	escript _build/default/lib/wasm/scripts/wasm-units.escript \
	    _build/default/lib/pdp11_beam

# Rebuild priv/pdp11.wasm from SIMH. Needs the WASI SDK (see the script).
wasm:
	scripts/build-pdp11.sh wasm

# Check the native reference against test/ref/. Needs a C compiler.
ref: $(DISK)
	scripts/ref.sh

test:
	rebar3 ct

clean:
	rebar3 clean
	rm -f priv/pdp11.wasm.unit

distclean: clean
	rm -rf priv/disks _build
