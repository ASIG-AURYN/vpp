# Builds the spikes' BPF objects on the node (Rocky 10: clang, libbpf-devel,
# kernel-headers). make OUT=<dir> to put them elsewhere.
OUT ?= ../build
CLANG ?= clang
ARCH := $(shell uname -m | sed -e 's/x86_64/x86/' -e 's/aarch64/arm64/')
CFLAGS := -O2 -g -target bpf -D__TARGET_ARCH_$(ARCH) -Wall -Werror \
	-I../../../../src/plugins/auryn_spike/auryn -I/usr/include/$(shell uname -m)-linux-gnu

all: $(OUT)/auryn_xdp.o $(OUT)/auryn_xdp_nopin.o $(OUT)/hairpin.o

$(OUT)/auryn_xdp_nopin.o: auryn_xdp.bpf.c
	@mkdir -p $(OUT)
	$(CLANG) $(CFLAGS) -DAURYN_XDP_NO_PIN -c $< -o $@

$(OUT)/%.o: %.bpf.c
	@mkdir -p $(OUT)
	$(CLANG) $(CFLAGS) -c $< -o $@

clean:
	rm -f $(OUT)/auryn_xdp.o $(OUT)/auryn_xdp_nopin.o $(OUT)/hairpin.o

.PHONY: all clean
