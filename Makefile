SHELL := /bin/bash

IMAGE_REGISTRY ?= workerd-operator
IMAGE_TAG      ?= latest

.PHONY: all build test clean \
        build-rpc build-operator build-api build-ui \
        test-rpc test-operator test-api test-ui \
        docker-build deploy-crds deploy undeploy \
        multi-pop-up multi-pop-down multi-pop-status \
        east-west-up east-west-status east-west-verify east-west-down \
        azure-east-west-up azure-east-west-down \
        docs-dev docs-build

all: build

build: build-rpc build-operator build-api build-ui

build-rpc:
	@echo "==> Building Erlang/OTP RPC layer (rpc/)"
	$(MAKE) -C rpc build

build-operator:
	@echo "==> Building Go Kubernetes Operator (operator/)"
	cd operator && go build -o ../bin/workerd-operator ./cmd/operator

build-api:
	@echo "==> Building Go Wrangler API, Gateway & Anycast Router (api/)"
	cd api && go build -o ../bin/workerd-api ./cmd/api
	@if [ -d api/cmd/anycast-router ]; then \
		cd api && go build -o ../bin/anycast-router ./cmd/anycast-router; \
	fi

build-ui:
	@echo "==> Building Web UI (ui/)"
	cd ui && npm install && npm run build

test: test-rpc test-operator test-api test-ui

test-rpc:
	@echo "==> Testing Erlang/OTP RPC layer (rpc/)"
	$(MAKE) -C rpc test

test-operator:
	@echo "==> Testing Go Operator (operator/)"
	cd operator && go test -v ./...

test-api:
	@echo "==> Testing Go API, Gateway & Anycast Router (api/)"
	cd api && go test -v ./...

test-ui:
	@echo "==> Checking Web UI build (ui/)"
	cd ui && npm run build

docker-build:
	docker build -f deploy/docker/Dockerfile.rpc -t $(IMAGE_REGISTRY)/rpc:$(IMAGE_TAG) .
	docker build -f deploy/docker/Dockerfile.operator -t $(IMAGE_REGISTRY)/operator:$(IMAGE_TAG) .
	docker build -f deploy/docker/Dockerfile.api -t $(IMAGE_REGISTRY)/api:$(IMAGE_TAG) .
	@if [ -d api/cmd/anycast-router ]; then \
		docker build -f deploy/docker/Dockerfile.anycast -t $(IMAGE_REGISTRY)/anycast-router:$(IMAGE_TAG) .; \
	fi

deploy-crds:
	kubectl apply -f deploy/crds/

deploy: deploy-crds
	kubectl apply -f deploy/manifests/

undeploy:
	kubectl delete -f deploy/manifests/ --ignore-not-found
	kubectl delete -f deploy/crds/ --ignore-not-found

multi-pop-up:
	./scripts/spin-up-pops.sh up

multi-pop-status:
	./scripts/spin-up-pops.sh status

multi-pop-down:
	./scripts/spin-up-pops.sh down

east-west-up:
	./scripts/spin-up-east-west.sh up

east-west-status:
	./scripts/spin-up-east-west.sh status

east-west-verify:
	./scripts/spin-up-east-west.sh verify

east-west-down:
	./scripts/spin-up-east-west.sh down

azure-east-west-up:
	./scripts/azure-east-west-up.sh

azure-east-west-down:
	./scripts/azure-east-west-down.sh

docs-dev:
	npm --prefix website run docs:dev

docs-build:
	npm --prefix website run docs:build

clean:
	rm -rf bin/ rpc/ebin/*.beam ui/dist/
