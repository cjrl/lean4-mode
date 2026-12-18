EMACS ?= emacs
BATCH  = $(EMACS) -Q --batch -l test/test-init.el

## Where test dependencies live.  test-eglot-latest uses its own directory
## so the newest Eglot never leaks into the regular runs.
DEPS_DIR ?= .deps
export LEAN4_TEST_DEPS_DIR = $(abspath $(DEPS_DIR))/elpa

SRCS   = $(filter-out lean4-mode-autoloads.el,$(wildcard lean4-*.el))
UNIT   = test/lean4-mode-test.el
INTEG  = test/lean4-integration-test.el

.PHONY: all deps compile test test-eglot-latest unit integration infoview xwidget bench lint checkdoc clean distclean

all: compile test lint

deps: $(DEPS_DIR)/.stamp
$(DEPS_DIR)/.stamp: test/install-deps.el
	$(BATCH) -l test/install-deps.el
	@mkdir -p $(DEPS_DIR) && touch $@

## With LEAN4_TEST_LATEST_EGLOT set, check ELPA for a newer Eglot every run.
ifdef LEAN4_TEST_LATEST_EGLOT
.PHONY: $(DEPS_DIR)/.stamp
endif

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

## The infoview in a real xwidget buffer (WebKitGTK).  Needs an Emacs
## built with xwidgets; without a $DISPLAY it runs under xvfb-run.  The
## DMA-BUF renderer needs a GPU, which virtual displays lack.
XWIDGET_CHECK_REPORT ?= /tmp/lean4-xwidget-check.txt
export XWIDGET_CHECK_REPORT
xwidget: deps clean
	@WEBKIT_DISABLE_DMABUF_RENDERER=1 timeout 900 \
	  $(if $(DISPLAY),,xvfb-run -a -s "-screen 0 1600x1000x24") \
	  $(EMACS) -Q -l test/test-init.el -l test/xwidget-check.el; \
	  status=$$?; cat $(XWIDGET_CHECK_REPORT) 2>/dev/null; exit $$status

test: unit integration infoview

## Everything again, against the newest Eglot on GNU ELPA (in .deps-latest/).
test-eglot-latest:
	$(MAKE) DEPS_DIR=.deps-latest LEAN4_TEST_LATEST_EGLOT=1 compile unit integration infoview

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
	rm -rf .deps .deps-latest
