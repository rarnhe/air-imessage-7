.PHONY: all build package test verify clean

all: build

build package:
	@node scripts/build-ios7.ts

test:
	@node tests/run-tests.ts

verify: test build
	@node scripts/verify-packages.ts

clean:
	@$(MAKE) -C tests clean
	@rm -rf /tmp/airimessage7-build.* /tmp/imagent-build.* dist
