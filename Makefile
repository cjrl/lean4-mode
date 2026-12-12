EMACS ?= emacs
BATCH  = $(EMACS) -Q --batch -l test/test-init.el

SRCS   = $(filter-out lean4-mode-autoloads.el,$(wildcard lean4-*.el))
UNIT   = test/lean4-mode-test.el
INTEG  = test/lean4-integration-test.el

.PHONY: all deps compile test unit integration infoview bench lint checkdoc clean distclean

all: compile test lint

deps: .deps/.stamp
.deps/.stamp: test/install-deps.el
	$(BATCH) -l test/install-deps.el
	@mkdir -p .deps && touch $@

## Byte-compile with warnings treated as errors.
compile: deps
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(SRCS)

## Fast unit tests (no Lean toolchain needed).
## Tests run from source: .elc files compiled against other dependency
## versions (e.g. a different Flymake) would misbehave.
unit: deps clean
	$(BATCH) -l $(UNIT) -f ert-run-tests-batch-and-exit

## End-to-end tests against a real `lake serve'.  Skipped if `lake' is
## not on PATH.  Set LEAN4_TEST_TOOLCHAIN to pin a toolchain.
integration: deps clean
	$(BATCH) -l $(INTEG) -f ert-run-tests-batch-and-exit

## The hosted VS Code infoview, in headless Chrome (needs lake, node, Chrome).
infoview: deps clean
	$(BATCH) -l test/lean4-infoview-test.el --eval '(ert-run-tests-batch-and-exit "^lean4-ivtest-")'

test: unit integration infoview

## Measure overhead on a real file: make bench FILE=~/mathlib4/Mathlib/Order/Filter/Basic.lean
bench: deps clean
	$(BATCH) -l test/bench.el

lint: deps
	$(BATCH) --eval '(require (quote package-lint))' \
	  --eval '(setq package-lint-main-file "lean4-mode.el")' \
	  -f package-lint-batch-and-exit $(SRCS)

checkdoc: deps
	$(BATCH) -l test/checkdoc-batch.el $(SRCS)

clean:
	rm -f *.elc test/*.elc

distclean: clean
	rm -rf .deps
