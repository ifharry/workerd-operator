SHELL := /bin/bash

ERL       ?= erl
ERLC      ?= erlc
EBIN_DIR  := ebin
TEST_EBIN := test_ebin
CORE_SRC_FILES    := $(wildcard src/*.erl)
BINDING_SRC_FILES := $(wildcard src/bindings/*.erl)
SRC_FILES         := $(CORE_SRC_FILES) $(BINDING_SRC_FILES)
BEAM_FILES        := $(patsubst src/%.erl,$(EBIN_DIR)/%.beam,$(CORE_SRC_FILES)) \
                     $(patsubst src/bindings/%.erl,$(EBIN_DIR)/%.beam,$(BINDING_SRC_FILES))
TEST_FILES        := $(wildcard test/*_tests.erl)
TEST_BEAMS        := $(patsubst test/%.erl,$(TEST_EBIN)/%.beam,$(TEST_FILES))
CLUSTER_TESTS     := workerd_rpc_cluster_tests workerd_rpc_federation_tests
UNIT_TEST_MODS    := $(filter-out $(CLUSTER_TESTS),$(sort $(basename $(notdir $(TEST_FILES)))))
APP_FILE          := $(EBIN_DIR)/workerd_rpc.app

ERLC_FLAGS := -Wall -Werror +debug_info

.PHONY: all build test test-unit test-cluster run clean

all: build

$(EBIN_DIR):
	@mkdir -p $(EBIN_DIR)

$(TEST_EBIN):
	@mkdir -p $(TEST_EBIN)

$(EBIN_DIR)/workerd_rpc_binding.beam: src/workerd_rpc_binding.erl | $(EBIN_DIR)
	$(ERLC) $(ERLC_FLAGS) -o $(EBIN_DIR) $<

$(EBIN_DIR)/workerd_native_binding.beam: src/workerd_native_binding.erl | $(EBIN_DIR)
	$(ERLC) $(ERLC_FLAGS) -o $(EBIN_DIR) $<

$(EBIN_DIR)/%.beam: src/%.erl $(EBIN_DIR)/workerd_rpc_binding.beam $(EBIN_DIR)/workerd_native_binding.beam | $(EBIN_DIR)
	$(ERLC) $(ERLC_FLAGS) -pa $(EBIN_DIR) -o $(EBIN_DIR) $<

$(EBIN_DIR)/%.beam: src/bindings/%.erl $(EBIN_DIR)/workerd_rpc_binding.beam $(EBIN_DIR)/workerd_native_binding.beam | $(EBIN_DIR)
	$(ERLC) $(ERLC_FLAGS) -pa $(EBIN_DIR) -o $(EBIN_DIR) $<

$(APP_FILE): src/workerd_rpc.app.src $(BEAM_FILES) | $(EBIN_DIR)
	@mods=$$(for f in $(SRC_FILES); do basename "$$f" .erl; done | sort | paste -sd, -); \
	sed "s/%%MODULES%%/$${mods}/g" src/workerd_rpc.app.src > $(APP_FILE)

build: $(BEAM_FILES) $(APP_FILE)
	@echo "==> Built workerd_rpc ($(words $(BEAM_FILES)) modules)"

$(TEST_EBIN)/%.beam: test/%.erl | $(TEST_EBIN)
	$(ERLC) $(ERLC_FLAGS) -pa $(EBIN_DIR) -o $(TEST_EBIN) $<

test-unit: build $(TEST_BEAMS)
	@echo "==> Running unit, integration, native bindings, storage backends & Phase 6 EUnit suites..."
	@mods=$$(echo "$(UNIT_TEST_MODS)" | tr ' ' ','); \
	$(ERL) -noshell -pa $(EBIN_DIR) -pa $(TEST_EBIN) \
		-eval "case eunit:test([$${mods}], [verbose]) of ok -> init:stop(0); error -> init:stop(1) end."

test-cluster: build $(TEST_BEAMS)
	@echo "==> Running 2-node cluster, leader failover & 2-POP federation EUnit suites..."
	@NODE_ID=$$$$; \
	$(ERL) -noshell -sname "workerd_rpc_ctest_$${NODE_ID}" -setcookie workerd_rpc_test_cookie \
		-pa $(EBIN_DIR) -pa $(TEST_EBIN) \
		-eval 'case eunit:test([workerd_rpc_cluster_tests, workerd_rpc_federation_tests], [verbose]) of ok -> init:stop(0); error -> init:stop(1) end.'

test: test-unit test-cluster
	@echo "==> All workerd_rpc tests passed!"

run: build
	@./scripts/start.sh

clean:
	rm -rf $(EBIN_DIR) $(TEST_EBIN) erl_crash.dump
