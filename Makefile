SWIFT_JOBS ?= $(shell sysctl -n hw.logicalcpu)
BIN_DIR ?= $(HOME)/Developer/tools
export TEST_FILTER
export WAIT_SECONDS

.PHONY: build release test performance-test test-xcode-slot install

build:
	@Scripts/with-compilation-lease swift build --jobs $(SWIFT_JOBS)

release:
	@Scripts/with-compilation-lease swift build --configuration release --jobs $(SWIFT_JOBS)

test:
	@if [ "$${AGENTBUILD_TEST_XCODE_SLOT:-}" = "1" ]; then \
		printf '%s\n' 'Use make test-xcode-slot for compilation-performing Xcode slot integration tests.' >&2; \
		exit 2; \
	fi
	@Scripts/with-compilation-lease swift build --build-tests --jobs $(SWIFT_JOBS)
	@set -eu; set --; if [ -n "$${TEST_FILTER:-}" ]; then set -- --filter "$$TEST_FILTER"; fi; \
		if [ -n "$${WAIT_SECONDS:-}" ]; then \
			Scripts/with-test-lease --wait-seconds "$$WAIT_SECONDS" -- swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS) "$$@"; \
		else \
			Scripts/with-test-lease -- swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS) "$$@"; \
		fi

performance-test:
	@if [ "$${AGENTBUILD_TEST_XCODE_SLOT:-}" = "1" ]; then \
		printf '%s\n' 'Use make test-xcode-slot for compilation-performing Xcode slot integration tests.' >&2; \
		exit 2; \
	fi
	@Scripts/with-compilation-lease swift build --build-tests --jobs $(SWIFT_JOBS)
	@set -eu; set --; if [ -n "$${TEST_FILTER:-}" ]; then set -- --filter "$$TEST_FILTER"; fi; \
		if [ -n "$${WAIT_SECONDS:-}" ]; then \
			Scripts/with-test-lease --performance --wait-seconds "$$WAIT_SECONDS" -- swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS) "$$@"; \
		else \
			Scripts/with-test-lease --performance -- swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS) "$$@"; \
		fi

test-xcode-slot:
	@Scripts/with-compilation-lease swift build --build-tests --jobs $(SWIFT_JOBS)
	@AGENTBUILD_TEST_XCODE_SLOT=1 swift test --skip-build --no-parallel --jobs $(SWIFT_JOBS) --filter WarmBuildSlotTests

install: release
	@Scripts/install-tool .build/release/agentbuild "$(BIN_DIR)"
