.PHONY: build pin-check gnovm gnovm-test ledger tm2-verify aionland-verify gnosight-certs tm2-sim tm2-sim-bug clean

AION_ROOT ?= ../aion
AIONC ?= $(AION_ROOT)/bin/aionc
STDLIB ?= $(AION_ROOT)/src/stdlib
GNOVM := ./bin/gnovm
CERT_DIR := ./bin/.certs
FILTER ?=

build: gnovm

pin-check:
	@AION_ROOT="$(AION_ROOT)" AIONC="$(AIONC)" bash scripts/check_aion_pin.sh

gnovm: pin-check
	@mkdir -p $(CERT_DIR)
	@test -f $(CERT_DIR)/ci.key || $(AIONC) cert keygen -o $(CERT_DIR)/ci >/dev/null
	@$(AIONC) check --sign-cert $(CERT_DIR)/ci.key --emit-cert $(CERT_DIR)/avl.cert.json $(STDLIB)/avl
	@$(AIONC) check $(if $(GNOPROVE),--gnoprove,) --pubkey $(CERT_DIR)/ci.pub --sign-cert $(CERT_DIR)/ci.key --dep-cert $(CERT_DIR)/avl.cert.json --emit-cert $(CERT_DIR)/gnovm.cert.json packages/gnovm
	@$(AIONC) build --pubkey $(CERT_DIR)/ci.pub --dep-cert $(CERT_DIR)/avl.cert.json --dep-cert $(CERT_DIR)/gnovm.cert.json apps/gnovm-runner/main.ao -o $(GNOVM)
	@echo "Built $(GNOVM) (certified packages/gnovm)"

gnovm-test: gnovm
	@python3 scripts/gnovm_test.py $(if $(VERBOSE),-v,) $(if $(SHOW),--show,) $(FILTER)

ledger: gnovm
	@python3 eval/ledger.py --self-test --verify --runner $(GNOVM)

tm2-verify: gnovm
	@AION_ROOT="$(AION_ROOT)" AIONC="$(AIONC)" STDLIB="$(STDLIB)" bash scripts/verify_tm2.sh

aionland-verify: gnovm tm2-verify
	@AION_ROOT="$(AION_ROOT)" AIONC="$(AIONC)" STDLIB="$(STDLIB)" bash scripts/verify_aionland.sh

gnosight-certs: pin-check
	@AION_ROOT="$(AION_ROOT)" AIONC="$(AIONC)" STDLIB="$(STDLIB)" bash scripts/export_gnosight_certs.sh

tm2-sim: pin-check
	@$(AIONC) sim --seeds 1..200 --drop-bps 1500 --delay-ms 5..40 --partition --crash-wal apps/tm2-sim/main.ao

tm2-sim-bug: pin-check
	@$(AIONC) sim --seeds 1..100 --drop-bps 1500 --delay-ms 5..40 --partition --shrink apps/tm2-sim/main.ao -- --inject-bug=skip-quorum

clean:
	@rm -rf bin/ .aion/
