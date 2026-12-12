# Builds a fully static `crun` and installs it into priv/.
#
# This only runs when no precompiled artefact is available for the target
# (or when CRUNX_BUILD=1 forces a source build). Everything crun links
# against is built here from pinned, checksummed tarballs so nothing has to
# be installed in the target's sysroot.
#
# Variables supplied by elixir_make / Nerves:
#   MIX_APP_PATH   build output directory for the crunx application
#   CC             C compiler (a cross compiler when cross-compiling)
#   CFLAGS         extra compiler flags (Nerves passes sysroot flags here)
#
# Host tools needed for a source build: make, a C compiler with a static libc,
# cmake, gperf, python3, pkg-config, tar (with xz), sha256sum and curl or wget.

CRUN_VERSION = 1.31
CRUN_SHA256 = 17d04ba159fada1f1300a36b8afe869afb38bf1bbda28da052e83bb4bee20108
CRUN_URL = https://github.com/containers/crun/releases/download/$(CRUN_VERSION)/crun-$(CRUN_VERSION).tar.gz

JSONC_VERSION = 0.18
JSONC_SHA256 = 876ab046479166b869afc6896d288183bbc0e5843f141200c677b3e8dfb11724
JSONC_URL = https://s3.amazonaws.com/json-c_releases/releases/json-c-$(JSONC_VERSION).tar.gz

LIBCAP_VERSION = 2.78
LIBCAP_SHA256 = 0d621e562fd932ccf67b9660fb018e468a683d7b827541df27813228c996bb11
LIBCAP_URL = https://mirrors.edge.kernel.org/pub/linux/libs/security/linux-privs/libcap2/libcap-$(LIBCAP_VERSION).tar.xz

LIBSECCOMP_VERSION = 2.6.2
LIBSECCOMP_SHA256 = 6b845d352c6d7887d8d134c43d86850d40f5dcee11ad1675c18197ae4d869d42
LIBSECCOMP_URL = https://github.com/seccomp/libseccomp/releases/download/v$(LIBSECCOMP_VERSION)/libseccomp-$(LIBSECCOMP_VERSION).tar.gz

ifeq ($(MIX_APP_PATH),)
calling_from_make:
	mix compile
endif

# cc_precompiler can leave CC set but empty
ifeq ($(strip $(CC)),)
CC = cc
endif
HOST_CC ?= cc
TRIPLE := $(shell $(CC) -dumpmachine 2>/dev/null)
HOST_TRIPLE := $(shell $(HOST_CC) -dumpmachine 2>/dev/null)
# Ask the compiler for its binutils so that a bare CC is enough to cross-compile.
tool = $(shell command -v `$(CC) -print-prog-name=$(1)` 2>/dev/null || echo $(1))
AR := $(call tool,ar)
RANLIB := $(call tool,ranlib)
STRIP := $(call tool,strip)
OBJCOPY := $(call tool,objcopy)
ARCH := $(firstword $(subst -, ,$(TRIPLE)))

PRIV = $(MIX_APP_PATH)/priv
# One object tree per compiler so `mix elixir_make.precompile` can build
# several targets from the same checkout.
BUILD = $(MIX_APP_PATH)/obj/$(TRIPLE)
DL = $(or $(CRUNX_DL_DIR),$(MIX_APP_PATH)/obj/dl)
SYSROOT = $(BUILD)/sysroot

# Keep the caller's flags (Nerves puts --sysroot and tuning flags in CFLAGS)
# but make sure our own static libraries win.
DEP_CFLAGS = $(CFLAGS) -Os -fPIC
JOBS ?= $(shell nproc 2>/dev/null || echo 2)

# pkg-config must only ever see what we built, never the host's or the
# Nerves sysroot's libraries.
PKG_ENV = PKG_CONFIG_LIBDIR=$(SYSROOT)/lib/pkgconfig PKG_CONFIG_PATH= PKG_CONFIG_SYSROOT_DIR= PKG_CONFIG="pkg-config --static"

CRUN = $(PRIV)/crun

.PHONY: all clean
.NOTPARALLEL:

# make V=1 shows the commands
ifndef V
.SILENT:
endif

all: $(CRUN)

$(DL) $(BUILD) $(PRIV):
	mkdir -p $@

# $(call fetch,url,sha256,file)
define fetch
	@echo "  FETCH   $(notdir $(3))"
	@if command -v curl >/dev/null 2>&1; then \
	  curl -fsSL --retry 3 -o $(3).tmp $(1); \
	else \
	  wget -q -O $(3).tmp $(1); \
	fi
	@echo "$(2)  $(3).tmp" | sha256sum -c - >/dev/null || \
	  { echo "crunx: checksum mismatch for $(1)" >&2; rm -f $(3).tmp; exit 1; }
	@mv $(3).tmp $(3)
endef

$(DL)/crun-$(CRUN_VERSION).tar.gz: | $(DL)
	$(call fetch,$(CRUN_URL),$(CRUN_SHA256),$@)

$(DL)/json-c-$(JSONC_VERSION).tar.gz: | $(DL)
	$(call fetch,$(JSONC_URL),$(JSONC_SHA256),$@)

$(DL)/libcap-$(LIBCAP_VERSION).tar.xz: | $(DL)
	$(call fetch,$(LIBCAP_URL),$(LIBCAP_SHA256),$@)

$(DL)/libseccomp-$(LIBSECCOMP_VERSION).tar.gz: | $(DL)
	$(call fetch,$(LIBSECCOMP_URL),$(LIBSECCOMP_SHA256),$@)

## json-c
$(SYSROOT)/lib/libjson-c.a: $(DL)/json-c-$(JSONC_VERSION).tar.gz | $(BUILD)
	@echo "  BUILD   json-c $(JSONC_VERSION) ($(TRIPLE))"
	rm -rf $(BUILD)/json-c-$(JSONC_VERSION) $(BUILD)/json-c-build
	tar -xf $< -C $(BUILD)
	cmake -S $(BUILD)/json-c-$(JSONC_VERSION) -B $(BUILD)/json-c-build \
	  -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=$(ARCH) \
	  -DCMAKE_C_COMPILER="$(firstword $(CC))" \
	  -DCMAKE_C_FLAGS="$(wordlist 2,99,$(CC)) $(DEP_CFLAGS)" \
	  -DCMAKE_AR="$(AR)" -DCMAKE_RANLIB="$(RANLIB)" \
	  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
	  -DCMAKE_BUILD_TYPE=MinSizeRel \
	  -DCMAKE_INSTALL_PREFIX=$(SYSROOT) -DCMAKE_INSTALL_LIBDIR=lib \
	  -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_TESTING=OFF \
	  -DBUILD_APPS=OFF -DDISABLE_WERROR=ON -DENABLE_THREADING=OFF \
	  -DDISABLE_EXTRA_LIBS=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >$(BUILD)/json-c.log 2>&1 \
	  || { cat $(BUILD)/json-c.log; exit 1; }
	cmake --build $(BUILD)/json-c-build --target install -j $(JOBS) >>$(BUILD)/json-c.log 2>&1 \
	  || { cat $(BUILD)/json-c.log; exit 1; }

## libcap
$(SYSROOT)/lib/libcap.a: $(DL)/libcap-$(LIBCAP_VERSION).tar.xz | $(BUILD)
	@echo "  BUILD   libcap $(LIBCAP_VERSION) ($(TRIPLE))"
	rm -rf $(BUILD)/libcap-$(LIBCAP_VERSION)
	tar -xf $< -C $(BUILD)
	$(MAKE) -C $(BUILD)/libcap-$(LIBCAP_VERSION)/libcap \
	  CC="$(CC)" AR="$(AR)" RANLIB="$(RANLIB)" OBJCOPY="$(OBJCOPY)" BUILD_CC="$(HOST_CC)" \
	  COPTS="$(DEP_CFLAGS)" SHARED=no PTHREADS=no \
	  BUILD_CFLAGS="-O2" BUILD_LDFLAGS="" \
	  prefix=$(SYSROOT) lib=lib install-static >$(BUILD)/libcap.log 2>&1 \
	  || { cat $(BUILD)/libcap.log; exit 1; }

## libseccomp
$(SYSROOT)/lib/libseccomp.a: $(DL)/libseccomp-$(LIBSECCOMP_VERSION).tar.gz | $(BUILD)
	@echo "  BUILD   libseccomp $(LIBSECCOMP_VERSION) ($(TRIPLE))"
	rm -rf $(BUILD)/libseccomp-$(LIBSECCOMP_VERSION)
	tar -xf $< -C $(BUILD)
	cd $(BUILD)/libseccomp-$(LIBSECCOMP_VERSION) && \
	  ./configure --host=$(TRIPLE) --build=$(HOST_TRIPLE) --prefix=$(SYSROOT) --libdir=$(SYSROOT)/lib \
	    --disable-shared --enable-static --disable-python \
	    CC="$(CC)" AR="$(AR)" RANLIB="$(RANLIB)" CFLAGS="$(DEP_CFLAGS)" >$(BUILD)/libseccomp.log 2>&1 \
	  || { cat $(BUILD)/libseccomp.log; exit 1; }
	{ $(MAKE) -C $(BUILD)/libseccomp-$(LIBSECCOMP_VERSION)/include install && \
	  $(MAKE) -C $(BUILD)/libseccomp-$(LIBSECCOMP_VERSION)/src -j $(JOBS) install; } >>$(BUILD)/libseccomp.log 2>&1 \
	  || { cat $(BUILD)/libseccomp.log; exit 1; }

## crun
$(BUILD)/crun-$(CRUN_VERSION)/crun: $(DL)/crun-$(CRUN_VERSION).tar.gz \
    $(SYSROOT)/lib/libjson-c.a $(SYSROOT)/lib/libcap.a $(SYSROOT)/lib/libseccomp.a
	@echo "  BUILD   crun $(CRUN_VERSION) ($(TRIPLE))"
	rm -rf $(BUILD)/crun-$(CRUN_VERSION)
	tar -xf $< -C $(BUILD)
	cd $(BUILD)/crun-$(CRUN_VERSION) && $(PKG_ENV) \
	  ./configure --host=$(TRIPLE) --build=$(HOST_TRIPLE) --prefix=/usr \
	    --enable-static --disable-shared --disable-systemd --disable-criu --disable-dl \
	    --enable-caps --enable-seccomp --enable-bpf --enable-embedded-blake3 \
	    CC="$(CC)" AR="$(AR)" RANLIB="$(RANLIB)" \
	    CFLAGS="$(CFLAGS) -Os" \
	    CPPFLAGS="-I$(SYSROOT)/include" \
	    LDFLAGS="-L$(SYSROOT)/lib" >$(BUILD)/crun.log 2>&1 \
	  || { cat $(BUILD)/crun.log; exit 1; }
	$(PKG_ENV) $(MAKE) -C $(BUILD)/crun-$(CRUN_VERSION) -j $(JOBS) LDFLAGS="-L$(SYSROOT)/lib -all-static" >>$(BUILD)/crun.log 2>&1 \
	  || { cat $(BUILD)/crun.log; exit 1; }

$(CRUN): $(BUILD)/crun-$(CRUN_VERSION)/crun | $(PRIV)
	cp $< $@.tmp
	$(STRIP) $@.tmp
	mv $@.tmp $@

clean:
	rm -rf $(MIX_APP_PATH)/obj $(CRUN)
