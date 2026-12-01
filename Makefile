# EasyVirtualAudio — builds the HAL driver and the menu-bar app with the Command Line Tools only.
#
#   make                 build driver + app (+ eva-probe)
#   make install-driver  install the driver (sudo; restarts coreaudiod — audio drops briefly)
#   make install-app     copy the app to /Applications
#   make run             launch the installed app
#   make test            unit tests (Swift Testing; FILTER=Migration runs a subset);  make test-tsan  with ThreadSanitizer
#   make driver-test     load the built driver in-process with a fake HAL host (no install)
#   make swap-test       driver replacement (backup, restore, recovery) on a temp folder
#   make release-test    release rehearsal with throwaway keys: build.sh and publish-release.sh
#   make check-strings   every localized key has an English and a German entry
#
# SIGN_ID: codesigning identity for the driver and the app. "-" = ad hoc, which makes macOS
# ask for microphone access again after every rebuild; any identity in your keychain works,
# e.g. make SIGN_ID="Apple Development: …". Releases go through ./build.sh --release, which
# passes the Developer ID identity and RELEASE=1 (hardened runtime plus a secure timestamp).

SIGN_ID       ?= -
RELEASE       ?= 0
DRIVER_TRACE  ?= 0
VERSION       := $(shell tr -d '[:space:]' < VERSION)
BUILD_NUMBER  ?= $(shell git rev-list --count HEAD 2>/dev/null || echo 0)
BUILD_ID      := $(VERSION)-$(shell git rev-parse --short HEAD 2>/dev/null || echo nogit)-$(shell date +%Y%m%d%H%M%S)
# The whole commit, which publish-release.sh compares with the release tag on GitHub.
BUILD_COMMIT  := $(shell git rev-parse HEAD 2>/dev/null || echo nogit)
MIN_MACOS     := 15.0
SPARKLE_PUBLIC_KEY ?=

ifeq ($(RELEASE),1)
CODESIGN_FLAGS := --options runtime --timestamp
else
CODESIGN_FLAGS := --options runtime --timestamp=none
endif
# The hardened runtime's library validation only loads frameworks signed by the app's own team,
# and ad hoc code has no team, so an ad hoc app with the runtime cannot load Sparkle.framework.
# Ad hoc builds therefore sign the app itself without the runtime; any real identity keeps it.
ifeq ($(SIGN_ID),-)
APP_CODESIGN_FLAGS := --timestamp=none
else
APP_CODESIGN_FLAGS := $(CODESIGN_FLAGS)
endif

# Build output lives outside the repo: this checkout is inside iCloud Drive, whose File
# Provider tags bundle directories (breaking codesign) and can stall loading fresh binaries.
CACHE         ?= $(HOME)/Library/Caches/EasyVirtualAudio
BUILD         ?= $(CACHE)/build
SPM_SCRATCH   ?= $(CACHE)/spm
# make splits paths on spaces, so a cache path with one would scatter the build.
ifneq ($(words $(CACHE) $(BUILD) $(SPM_SCRATCH)),3)
$(error CACHE, BUILD and SPM_SCRATCH must not contain spaces: "$(CACHE)")
endif
SWIFTPM       := swift build --scratch-path $(SPM_SCRATCH)
OBJ           := $(BUILD)/obj

DRIVER_NAME   := EasyVirtualAudio.driver
DRIVER        := $(BUILD)/$(DRIVER_NAME)
DRIVER_BIN    := $(OBJ)/EasyVirtualAudio-driver
DRIVER_STAMP  := $(DRIVER)/Contents/_CodeSignature/CodeResources
APP_NAME      := EasyVirtualAudio.app
APP           := $(BUILD)/$(APP_NAME)

ARCHFLAGS     := -arch arm64 -mmacosx-version-min=$(MIN_MACOS)
ASPL          := Driver/vendor/libASPL
ASPL_SRCS     := $(wildcard $(ASPL)/src/*.cpp)
DRV_SRCS      := $(wildcard Driver/src/*.cpp)
SHARED_SRCS   := Shared/daf_vring.c Shared/daf_shm.c

ASPL_OBJS     := $(patsubst $(ASPL)/src/%.cpp,$(OBJ)/aspl/%.o,$(ASPL_SRCS))
DRV_OBJS      := $(patsubst Driver/src/%.cpp,$(OBJ)/driver/%.o,$(DRV_SRCS))
SHARED_OBJS   := $(patsubst Shared/%.c,$(OBJ)/shared/%.o,$(SHARED_SRCS))

ASPL_CXXFLAGS := -std=c++17 -O2 -g $(ARCHFLAGS) -fvisibility=hidden -fvisibility-inlines-hidden \
                 -I$(ASPL)/include -I$(ASPL)/src -w -MMD -MP
DRV_CXXFLAGS  := -std=c++20 -O2 -g $(ARCHFLAGS) -fvisibility=hidden -fvisibility-inlines-hidden \
                 -Wall -Wextra -Wno-unused-parameter -MMD -MP \
                 -isystem $(ASPL)/include -IShared/include -DDAF_DRIVER_TRACE=$(DRIVER_TRACE)
SHARED_CFLAGS := -std=c17 -O2 -g $(ARCHFLAGS) -Wall -Wextra -Wfunction-effects \
                 -Werror=function-effects -IShared/include -MMD -MP

.PHONY: all driver app test test-tsan driver-test swap-test release-test check-strings install-driver \
        uninstall-driver install-app run clean reset-tcc logs

all: app

# build.sh --release holds $(BUILD)/.release-lock while it builds and packages; any other make
# that would replace the driver or the app in that BUILD folder stops instead (build.sh's own
# make sets EVA_RELEASE_BUILD).
RELEASE_GUARD = if [ -z "$(EVA_RELEASE_BUILD)" ] && [ -e "$(BUILD)/.release-lock" ] \
	&& ! lockf -s -t 0 "$(BUILD)/.release-lock" true; then \
	echo "make: a release build is using $(BUILD); wait for it or set another BUILD" >&2; exit 1; fi

# ---------------------------------------------------------------- driver

driver: $(DRIVER_STAMP)

$(OBJ)/aspl/%.o: $(ASPL)/src/%.cpp
	@mkdir -p $(dir $@)
	clang++ $(ASPL_CXXFLAGS) -c $< -o $@

$(OBJ)/driver/%.o: Driver/src/%.cpp
	@mkdir -p $(dir $@)
	clang++ $(DRV_CXXFLAGS) -c $< -o $@

$(OBJ)/shared/%.o: Shared/%.c
	@mkdir -p $(dir $@)
	clang $(SHARED_CFLAGS) -c $< -o $@

$(DRIVER_BIN): $(ASPL_OBJS) $(DRV_OBJS) $(SHARED_OBJS)
	@mkdir -p $(dir $@)
	clang++ $(ARCHFLAGS) -bundle -o $@ $^ \
		-framework CoreFoundation -framework CoreAudio \
		-Wl,-exported_symbol,_DAF_Create -Wl,-dead_strip

# The bundle is assembled from scratch whenever the binary changes: never modify a signed
# binary in place (the kernel caches code signatures per file). The build ID is a content
# hash, so the app only reports the installed driver as outdated when the driver changed.
# Rewritten only when the number changes, so the driver's Info.plist follows BUILD_NUMBER.
BUILD_NUMBER_STAMP := $(OBJ)/build-number
$(shell mkdir -p $(OBJ); [ "$$(cat $(BUILD_NUMBER_STAMP) 2>/dev/null)" = "$(BUILD_NUMBER)" ] || echo "$(BUILD_NUMBER)" > $(BUILD_NUMBER_STAMP))

# Same for the signing identity and flags: a release build never reuses an ad hoc driver.
SIGN_STAMP := $(OBJ)/sign-config
SIGN_CONFIG := $(SIGN_ID) $(CODESIGN_FLAGS)
$(shell [ "$$(cat $(SIGN_STAMP) 2>/dev/null)" = '$(SIGN_CONFIG)' ] || printf '%s\n' '$(SIGN_CONFIG)' > $(SIGN_STAMP))

$(DRIVER_STAMP): $(DRIVER_BIN) Driver/Info.plist.in VERSION $(BUILD_NUMBER_STAMP) $(SIGN_STAMP)
	@$(RELEASE_GUARD)
	rm -rf $(DRIVER)
	mkdir -p $(DRIVER)/Contents/MacOS
	cp $(DRIVER_BIN) $(DRIVER)/Contents/MacOS/EasyVirtualAudio
	hash=$$(shasum -a 256 $(DRIVER_BIN) | cut -c1-12); \
		sed -e 's/@VERSION@/$(VERSION)/g' -e 's/@BUILD_NUMBER@/$(BUILD_NUMBER)/g' \
		-e "s/@BUILD_ID@/$(VERSION)-$$hash/g" Driver/Info.plist.in > $(DRIVER)/Contents/Info.plist
	plutil -lint $(DRIVER)/Contents/Info.plist >/dev/null
	codesign --force --sign "$(SIGN_ID)" $(CODESIGN_FLAGS) $(DRIVER)
	@echo "built $(DRIVER)"

install-driver: driver
	sudo scripts/install-driver.sh $(DRIVER)

uninstall-driver:
	sudo scripts/uninstall-driver.sh

$(BUILD)/driver_harness: Driver/tests/driver_harness.cpp $(SHARED_OBJS) Shared/include/daf_protocol.h
	@mkdir -p $(dir $@)
	clang++ -std=c++20 -O1 -g $(ARCHFLAGS) -Wall -IShared/include $< $(SHARED_OBJS) -o $@ \
		-framework CoreFoundation -framework CoreAudio

driver-test: driver $(BUILD)/driver_harness
	$(BUILD)/driver_harness $(DRIVER)

# ---------------------------------------------------------------- app

SPM_BIN = $(shell $(SWIFTPM) -c release --show-bin-path 2>/dev/null)
SPARKLE_EMBED := $(SPM_SCRATCH)/checkouts/EasyKit/Scripts/embed-sparkle.sh

app: driver
	$(SWIFTPM) -c release --product EasyVirtualAudio
	$(SWIFTPM) -c release --product eva-probe
	@$(RELEASE_GUARD)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Library/Drivers
	sed -e 's/@VERSION@/$(VERSION)/g' -e 's/@BUILD_NUMBER@/$(BUILD_NUMBER)/g' \
		-e 's/@BUILD_ID@/$(BUILD_ID)/g' -e 's/@BUILD_COMMIT@/$(BUILD_COMMIT)/g' App/Info.plist.in > $(APP)/Contents/Info.plist
	if [ -n "$(SPARKLE_PUBLIC_KEY)" ]; then \
		plutil -insert SUPublicEDKey -string "$(SPARKLE_PUBLIC_KEY)" $(APP)/Contents/Info.plist; fi
	plutil -lint $(APP)/Contents/Info.plist >/dev/null
	cp $(SPM_BIN)/EasyVirtualAudio $(APP)/Contents/MacOS/EasyVirtualAudio
	cp scripts/install-driver.sh scripts/uninstall-driver.sh scripts/driver-swap.sh \
		$(APP)/Contents/Resources/
	ditto App/Resources $(APP)/Contents/Resources
	cp THIRD_PARTY_NOTICES.md LICENSE $(APP)/Contents/Resources/
	for f in $(APP)/Contents/Resources/*.lproj/*.strings*; do plutil -lint "$$f" >/dev/null || exit 1; done
	ditto $(DRIVER) $(APP)/Contents/Library/Drivers/$(DRIVER_NAME)
	rm -f $(BUILD)/eva-probe
	cp $(SPM_BIN)/eva-probe $(BUILD)/eva-probe
	# EasyKit's script copies Sparkle.framework into Contents/Frameworks, adds the runpath
	# @executable_path/../Frameworks and signs Sparkle's parts inside out (hardened runtime).
	$(SPARKLE_EMBED) $(APP) --sign "$(SIGN_ID)" $(if $(filter 1,$(RELEASE)),--timestamp) \
		--framework $(SPM_BIN)/Sparkle.framework
	# Inside out, no --deep: the embedded driver first, then the app with its entitlements.
	codesign --force --sign "$(SIGN_ID)" $(CODESIGN_FLAGS) $(APP)/Contents/Library/Drivers/$(DRIVER_NAME)
	codesign --force --sign "$(SIGN_ID)" $(APP_CODESIGN_FLAGS) --entitlements App/Entitlements.plist $(APP)
	codesign --verify --deep --strict $(APP)
	@echo "built $(APP) ($(BUILD_ID)), signed with '$(SIGN_ID)'"
	@echo "probe: $(BUILD)/eva-probe"

install-app: app
	rm -rf /Applications/$(APP_NAME)
	ditto $(APP) /Applications/$(APP_NAME)
	@echo "installed /Applications/$(APP_NAME)"

run:
	open /Applications/$(APP_NAME)

# ---------------------------------------------------------------- tests & misc

test:
	swift test --scratch-path $(SPM_SCRATCH) $(if $(FILTER),--filter '$(FILTER)')

test-tsan:
	swift test --scratch-path $(SPM_SCRATCH)-tsan --sanitize=thread

swap-test: driver
	scripts/test-driver-swap.sh $(DRIVER)

release-test:
	scripts/test-release.sh

# The compiler's own key extraction knows each interpolation's type (%lld vs %@); a separate
# scratch folder keeps the extra flag from rebuilding the normal build. Only recompiled files
# rewrite their .stringsdata, so the folder is kept between runs.
check-strings:
	mkdir -p $(SPM_SCRATCH)-strings/stringsdata
	swift build --scratch-path $(SPM_SCRATCH)-strings -c release --product EasyVirtualAudio -Xswiftc -emit-localized-strings \
		-Xswiftc -emit-localized-strings-path -Xswiftc $(SPM_SCRATCH)-strings/stringsdata >/dev/null
	scripts/check-strings.sh $(SPM_SCRATCH)-strings/stringsdata

reset-tcc:
	tccutil reset Microphone de.sakros.EasyVirtualAudio

logs:
	log stream --level debug --predicate 'subsystem BEGINSWITH "de.sakros.EasyVirtualAudio"'

# clean deletes while it holds the release lock (taken without waiting), so a release can't
# start between the check and the delete; the lock file itself stays.
clean:
	@mkdir -p "$(BUILD)"; lockf -s -t 0 "$(BUILD)/.release-lock" sh -c \
	  'find "$$1" -mindepth 1 -maxdepth 1 ! -name .release-lock -exec rm -rf {} + && shift && rm -rf "$$@"' \
	  clean "$(BUILD)" "$(SPM_SCRATCH)" "$(SPM_SCRATCH)-tsan" "$(SPM_SCRATCH)-strings"; \
	status=$$?; [ $$status -ne 75 ] || echo "make: a release build is using $(BUILD); wait for it or set another BUILD" >&2; exit $$status

-include $(ASPL_OBJS:.o=.d) $(DRV_OBJS:.o=.d) $(SHARED_OBJS:.o=.d)
