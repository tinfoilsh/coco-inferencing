REGISTRY=localhost:5001
MODEL=Qwen/Qwen3-0.6B
MODEL_LC=$(shell echo $(MODEL) | tr '[:upper:]' '[:lower:]')
MODCTL=modctl
SKOPEO=skopeo
SKOPEO_IMAGE?=quay.io/ifont/skopeo:dev
USE_SKOPEO_CONTAINER?=true
HF=hf
CACHEDIR=.modctl

# TLS configuration
USE_TLS?=false
SKOPEO_TLS_FLAGS=$(if $(filter true,$(USE_TLS)),,--dest-tls-verify=false --src-tls-verify=false)
PODMAN_TLS_FLAGS=$(if $(filter true,$(USE_TLS)),,--tls-verify=false)

# Skopeo command configuration
SKOPEO_CMD=$(if $(filter true,$(USE_SKOPEO_CONTAINER)),podman run --rm --net=host -v $(PWD):/workspace:Z -v $(PWD)/policy.json:/etc/containers/policy.json:Z -w /workspace $(SKOPEO_IMAGE),$(SKOPEO))

# Pod configuration variables
OCI_REGISTRY=$(REGISTRY)
MODEL_NAME=$(MODEL_LC)
ENCRYPTED_IMAGE=$(REGISTRY)/$(MODEL_LC):encrypted
DOWNLOADER_IMAGE=$(REGISTRY)/encrypted-model-downloader:latest

export

fetch:	## Fetch image from Huggingface
	$(HF) download $(MODEL) --local-dir model

oci:	## Build OCI artifact for model
	$(MODCTL) modelfile generate model
	$(MODCTL) build --storage-dir $(CACHEDIR) -t localhost/$(MODEL_LC):latest -f Modelfile model
	./modctl-to-oci.sh localhost/$(MODEL_LC) latest $(CACHEDIR) staging

gen-keys:	## Generate crypto keypair
	openssl genpkey -algorithm RSA -out private.pem -pkeyopt rsa_keygen_bits:4096
	openssl rsa -pubout -in private.pem -out public.pem

encrypt:	## Encrypt the model (registry -> registry)
	$(SKOPEO_CMD) copy --encryption-key jwe:public.pem $(SKOPEO_TLS_FLAGS) \
		dir:staging \
		docker://$(REGISTRY)/$(MODEL_LC):encrypted

decrypt:	## Decrypt the modek (registry -> registry)
	$(SKOPEO_CMD) copy --decryption-key private.pem $(SKOPEO_TLS_FLAGS) \
		docker://$(REGISTRY)/$(MODEL_LC):encrypted \
		dir:decrypted

pull:	## Pull and extract model from registry
	$(MODCTL) pull --extract-dir ramdisk --extract-from-remote --plain-http \
		$(REGISTRY)/$(MODEL_LC):decrypted

kind:	## Start a kind cluster with local registry
	envsubst < kind-config.yaml.tmpl > kind-config.yaml
	CLUSTER_NAME=coco CONFIG_FILE=kind-config.yaml ./kind-with-registry.sh

build-downloader:	## Build the encrypted model downloader container
	podman build -t $(REGISTRY)/encrypted-model-downloader:latest model-downloader

push-downloader:	## Push the encrypted model downloader container
	podman push $(PODMAN_TLS_FLAGS) $(REGISTRY)/encrypted-model-downloader:latest

build-push-downloader: build-downloader push-downloader	## Build and push the encrypted model downloader container

validate-config:	## Validate required configuration variables
	@echo "Validating configuration..."
	@if [ -z "$(REGISTRY)" ]; then echo "Error: REGISTRY not set"; exit 1; fi
	@if [ -z "$(MODEL_NAME)" ]; then echo "Error: MODEL_NAME not set"; exit 1; fi
	@if [ -z "$(DOWNLOADER_IMAGE)" ]; then echo "Error: DOWNLOADER_IMAGE not set"; exit 1; fi
	@if [ -z "$(OCI_REGISTRY)" ]; then echo "Error: OCI_REGISTRY not set"; exit 1; fi
	@echo "Configuration validation passed"

update-pod-config: validate-config	## Update pod YAML with current environment variables
	@echo "Updating pod YAML configuration..."
	@sed -e 's|localhost:5001/encrypted-model-downloader:latest|$(DOWNLOADER_IMAGE)|g' \
	     -e 's|value: "localhost:5001"|value: "$(OCI_REGISTRY)"|g' \
	     -e 's|value: "qwen/qwen3-0.6b"|value: "$(MODEL_NAME)"|g' \
	     -e '/name: USE_TLS/{n;s|value: "false"|value: "$(USE_TLS)"|;}' \
	     encrypted-model-pod.yaml > encrypted-model-pod.yaml.tmp
	@mv encrypted-model-pod.yaml.tmp encrypted-model-pod.yaml
	@echo "Pod YAML updated with:"
	@echo "  Downloader image: $(DOWNLOADER_IMAGE)"
	@echo "  OCI registry: $(OCI_REGISTRY)"
	@echo "  Model name: $(MODEL_NAME)"
	@echo "  Use TLS: $(USE_TLS)"

deploy-encrypted-pod: update-pod-config	## Deploy the encrypted model inference pod
	@echo "Deploying encrypted model inference pod..."
	@kubectl apply -f encrypted-model-pod.yaml

delete-pod:	## Delete the encrypted model inference pod
	kubectl delete pod encrypted-model-inference --ignore-not-found=true

wait-for-pod:	## Wait for pod to be running
	@echo "Waiting for pod to be ready..."
	@kubectl wait --for=condition=Ready pod/encrypted-model-inference --timeout=600s || \
	(echo "Pod failed to become ready. Checking logs..." && kubectl logs encrypted-model-inference -c model-downloader)

pod-status:	## Show pod status and logs
	@echo "=== Pod Status ==="
	@kubectl get pod encrypted-model-inference -o wide || echo "Pod not found"
	@echo ""
	@echo "=== Init Container Logs ==="
	@kubectl logs encrypted-model-inference -c model-downloader --tail=20 || echo "No logs available"

transfer-key:	## Transfer private key via kubectl cp (requires PRIVATE_KEY_PATH variable)
	@if [ -z "$(PRIVATE_KEY_PATH)" ]; then \
		echo "Error: Please specify PRIVATE_KEY_PATH variable"; \
		echo "Usage: make transfer-key PRIVATE_KEY_PATH=/path/to/your/private.pem"; \
		exit 1; \
	fi
	@echo "Transferring private key: $(PRIVATE_KEY_PATH)"
	@kubectl cp "$(PRIVATE_KEY_PATH)" encrypted-model-inference:/shared/keys/private.key -c model-downloader
	@echo "Private key transferred successfully!"

run:	## Run the inferencing pod
	envsubst < inference-pod.yaml | kubectl apply -f -

# Configuration targets for different scenarios
config-local:	## Configure for local registry (kind cluster)
	$(eval REGISTRY=$(REGISTRY))
	$(eval OCI_REGISTRY=$(OCI_REGISTRY))
	$(eval MODEL_NAME=$(MODEL_LC))
	$(eval ENCRYPTED_IMAGE=$(ENCRYPTED_IMAGE))
	$(eval DOWNLOADER_IMAGE=$(DOWNLOADER_IMAGE))
	@echo "Configuration set for local registry:"
	@echo "  REGISTRY: $(REGISTRY)"
	@echo "  OCI_REGISTRY: $(OCI_REGISTRY)"
	@echo "  MODEL_NAME: $(MODEL_NAME)"
	@echo "  ENCRYPTED_IMAGE: $(ENCRYPTED_IMAGE)"
	@echo "  DOWNLOADER_IMAGE: $(DOWNLOADER_IMAGE)"

config-quay:	## Configure for Quay.io registry
	$(eval OCI_REGISTRY=quay.io)
	$(eval ENCRYPTED_IMAGE=quay.io/$(shell echo $(USER))/$(MODEL_LC):encrypted)
	@echo "Configuration set for Quay.io registry:"
	@echo "  OCI_REGISTRY: $(OCI_REGISTRY)"
	@echo "  ENCRYPTED_IMAGE: $(ENCRYPTED_IMAGE)"

config-custom:	## Configure with custom variables (use CUSTOM_REGISTRY, CUSTOM_IMAGE)
	@if [ -z "$(CUSTOM_REGISTRY)" ]; then \
		echo "Error: Please specify CUSTOM_REGISTRY variable"; \
		echo "Usage: make config-custom CUSTOM_REGISTRY=your-registry.com CUSTOM_IMAGE=your-image:tag"; \
		exit 1; \
	fi
	@if [ -z "$(CUSTOM_IMAGE)" ]; then \
		echo "Error: Please specify CUSTOM_IMAGE variable"; \
		echo "Usage: make config-custom CUSTOM_REGISTRY=your-registry.com CUSTOM_IMAGE=your-image:tag"; \
		exit 1; \
	fi
	$(eval OCI_REGISTRY=$(CUSTOM_REGISTRY))
	$(eval ENCRYPTED_IMAGE=$(CUSTOM_IMAGE))
	@echo "Configuration set for custom registry:"
	@echo "  OCI_REGISTRY: $(OCI_REGISTRY)"
	@echo "  ENCRYPTED_IMAGE: $(ENCRYPTED_IMAGE)"

show-config:	## Show current configuration
	@echo "Current configuration:"
	@echo "  REGISTRY: $(REGISTRY)"
	@echo "  MODEL: $(MODEL)"
	@echo "  MODEL_LC: $(MODEL_LC)"
	@echo "  MODEL_NAME: $(MODEL_NAME)"
	@echo "  USE_TLS: $(USE_TLS)"
	@echo "  OCI_REGISTRY: $(OCI_REGISTRY)"
	@echo "  ENCRYPTED_IMAGE: $(ENCRYPTED_IMAGE)"
	@echo "  DOWNLOADER_IMAGE: $(DOWNLOADER_IMAGE)"
	@echo ""
	@echo "Skopeo Configuration:"
	@echo "  USE_SKOPEO_CONTAINER: $(USE_SKOPEO_CONTAINER)"
	@echo "  SKOPEO_IMAGE: $(SKOPEO_IMAGE)"
	@echo "  SKOPEO_CMD: $(SKOPEO_CMD)"
	@echo ""
	@echo "TLS Configuration:"
	@echo "  To enable TLS: make <target> USE_TLS=true"
	@echo "  To disable TLS: make <target> USE_TLS=false (default)"
	@echo ""
	@echo "Skopeo Usage:"
	@echo "  Use container: make <target> USE_SKOPEO_CONTAINER=true (default)"
	@echo "  Use local binary: make <target> USE_SKOPEO_CONTAINER=false"
	@echo "  Custom image: make <target> SKOPEO_IMAGE=your-registry/skopeo:tag"

# Complete workflow targets
deploy-complete: build-push-downloader deploy-encrypted-pod	## Complete deployment workflow

transfer-key-default:	## Transfer default private.pem key
	@echo "Transferring default private key: private.pem"
	@kubectl cp private.pem encrypted-model-inference:/shared/keys/private.key -c model-downloader
	@echo "Private key transferred successfully!"

transfer-and-wait: transfer-key wait-for-pod	## Transfer key and wait for pod completion

transfer-and-wait-default: transfer-key-default wait-for-pod	## Transfer default key and wait for pod completion

clean:	## Clean everything up, also deleting the kind cluster
	-rm -f Modelfile
	-rm -rf model
	-rm -rf ramdisk
	-rm -f kind-config.yaml
	-make delete-pod
	-kind delete cluster --name coco
	-podman rm -f kind-registry

configure-machine:	## Configure podman machine to use insecure registry
	envsubst < insecure-registry.conf.tmpl \
	| podman machine ssh 'cat > /etc/containers/registries.conf.d/insecure-registry.conf'

vllm-image:	## Build a vllm image
	mkdir -p cache
	podman build -t vllm-cpu -v `pwd`/cache:/root/.cache:z vllm

help:	## This help
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "\033[36m%-20s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: help
.DEFAULT_GOAL := help
