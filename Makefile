# The 2.11BSD disk image is someone else's build, under the Caldera and BSD
# licences beside it: it is downloaded and checked, never committed. The
# emulator module, priv/pdp11.wasm, is built from SIMH by `make wasm' and is
# committed, so that running needs no C toolchain.

DISK_SET = 211bsd_rpset.tgz
DISK_URL = http://www.retro11.de/data/oc_w11/oskits/$(DISK_SET)
DISK_SHA256 = 91737bebeb6c3c909b3b09b94741bf5b6d3042976902100d3a7d60511eb2f6f7
# The image as downloaded: never written, the checks start from a copy of
# it. The machine writes its own copy, ROOT_DISK.
DISK = priv/disks/211bsd_rp.dsk
ROOT_DISK = priv/disks/root.dsk

.PHONY: all fetch reset-disk unit run tcp shell wasm ref test clean distclean

all:
	rebar3 compile

# The disk image, about 36 MB to download and 174 MB on disk, and the
# machine's copy of it.
fetch: $(DISK) $(ROOT_DISK)

priv/disks/$(DISK_SET):
	mkdir -p priv/disks
	curl -fsSL -o $@.part $(DISK_URL)
	echo "$(DISK_SHA256)  $@.part" | shasum -a 256 -c -
	mv $@.part $@

$(DISK): | priv/disks/$(DISK_SET)
	tar -xzf priv/disks/$(DISK_SET) -C priv/disks
	chmod a-w $@

# Made only when it is not there: this is the file the machine writes, and
# nothing here replaces it behind your back.
$(ROOT_DISK): | $(DISK)
	cp $(DISK) $@
	chmod u+w $@

# Put the machine's disk back as the image was downloaded.
reset-disk: $(DISK)
	cp -f $(DISK) $(ROOT_DISK)
	chmod u+w $(ROOT_DISK)

# The emulator's compiled code, built ahead of time: about a minute and 4 GB
# of memory, once for a version of the module, of erlang_wasm and of OTP.
# The script leaves a unit that still matches alone, and builds it again
# after an upgrade of any of the three, which a file's date cannot tell.
# Without a unit the machine starts interpreted, 20 times slower, while
# erlang_wasm compiles in the background what it has run.
unit: all
	escript _build/default/lib/wasm/scripts/wasm-units.escript \
	    _build/default/lib/pdp11_beam

# 2.11BSD's console in this terminal. Ctrl-] quits.
run: unit $(ROOT_DISK)
	erl -noshell -pa _build/default/lib/*/ebin -s pdp11_beam main

# The console on a TCP port: socat -,raw,echo=0 TCP:127.0.0.1:2311
tcp: unit $(ROOT_DISK)
	erl -noshell -pa _build/default/lib/*/ebin -s pdp11_beam main_tcp

shell: all
	erl -pa _build/default/lib/*/ebin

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
