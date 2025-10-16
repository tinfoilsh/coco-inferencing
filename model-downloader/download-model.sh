#!/bin/bash
set -euo pipefail

# Colors and formatting
BOLD='\033[1m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
RESET='\033[0m'
CHECK="✓"
ARROW="→"
LOCK="🔒"
KEY="🔑"
BOX="📦"
ROCKET="🚀"

print_header() {
    echo -e "\n${BOLD}${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    echo -e "${BOLD}${CYAN}  $1${RESET}"
    echo -e "${BOLD}${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}\n"
}

print_step() {
    echo -e "${BOLD}${GREEN}${ARROW} $1${RESET}"
}

print_info() {
    echo -e "${CYAN}  $1${RESET}"
}

print_success() {
    echo -e "${BOLD}${GREEN}${CHECK} $1${RESET}"
}

print_waiting() {
    echo -e "${YELLOW}⏳ $1${RESET}"
}

print_header "${LOCK} Encrypted Model Download & Decryption ${LOCK}"

# Environment variables with defaults
PRIVATE_KEY_FILE="${PRIVATE_KEY_FILE:-/shared/keys/private.key}"
OCI_REGISTRY="${OCI_REGISTRY:-quay.io}"
MODEL_NAME="${MODEL_NAME:-qwen/qwen3-0.6b}"
MODEL_DIR="${MODEL_DIR:-/shared/ramdisk}"
USE_TLS="${USE_TLS:-false}"
DECRYPTED_DIR="${MODEL_DIR}/decrypted"

# Construct encrypted image name from registry and model name
ENCRYPTED_IMAGE="${OCI_REGISTRY}/${MODEL_NAME}:encrypted"

print_step "Configuration"
print_info "Private key file: ${PRIVATE_KEY_FILE}"
print_info "OCI registry: ${OCI_REGISTRY}"
print_info "Encrypted image: ${ENCRYPTED_IMAGE}"
print_info "Model directory (ramdisk): ${MODEL_DIR}"
print_info "Use TLS: ${USE_TLS}"
echo ""

# Create necessary directories in ramdisk (TEE encrypted memory)
mkdir -p "$MODEL_DIR"
mkdir -p "$DECRYPTED_DIR"
mkdir -p "$(dirname "$PRIVATE_KEY_FILE")"

print_header "${KEY} Step 1: Waiting for Private Key"
# Transfer key using: kubectl cp <key> encrypted-model-inference:/shared/keys/private.key -c model-downloader

while [ ! -f "$PRIVATE_KEY_FILE" ]; do
    print_waiting "Waiting for private key file..."
    sleep 5
done
print_success "Private key received!"
echo ""

# Verify key file permissions
chmod 400 "$PRIVATE_KEY_FILE"

print_header "${BOX} Step 2: Pulling & Decrypting Image"
print_step "Source: ${ENCRYPTED_IMAGE}"
print_step "Target: TEE encrypted ramdisk"
echo ""

# Configure TLS verification based on USE_TLS setting
if [ "$USE_TLS" = "true" ]; then
    TLS_FLAGS=""
    print_info "TLS verification: enabled"
else
    TLS_FLAGS="--src-tls-verify=false"
    print_info "TLS verification: disabled"
fi
echo ""

print_waiting "Downloading and decrypting layers..."
skopeo copy \
    --decryption-key "$PRIVATE_KEY_FILE" \
    $TLS_FLAGS \
    "docker://$ENCRYPTED_IMAGE" \
    "dir:$DECRYPTED_DIR"

echo ""
print_success "Image decrypted successfully!"
echo ""

print_header "${BOX} Step 3: Extracting Model Layers"

# Check if manifest.json exists in ramdisk
if [ ! -f "$DECRYPTED_DIR/manifest.json" ]; then
    echo -e "${BOLD}\033[0;31m✗ Error: manifest.json not found${RESET}"
    exit 1
fi

print_info "Found manifest.json"
echo ""

# Create final model directory within ramdisk
FINAL_MODEL_DIR="$MODEL_DIR/model"
mkdir -p "$FINAL_MODEL_DIR"

# Extract each layer from the manifest directly within ramdisk
LAYER_COUNT=$(jq -r '.layers | length' "$DECRYPTED_DIR/manifest.json")
CURRENT=0

for layer in $(jq -r '.layers[] | .digest' "$DECRYPTED_DIR/manifest.json"); do
    CURRENT=$((CURRENT + 1))
    layer_file="${layer:7}"  # Remove 'sha256:' prefix
    layer_path="$DECRYPTED_DIR/$layer_file"

    print_step "Extracting layer ${CURRENT}/${LAYER_COUNT}: ${layer_file:0:12}..."

    if [ -f "$layer_path" ]; then
        tar xf "$layer_path" -C "$FINAL_MODEL_DIR"
    else
        echo -e "${YELLOW}⚠ Warning: Layer file not found: $layer_path${RESET}"
    fi
done

echo ""
print_success "All layers extracted to TEE encrypted memory"
echo ""

print_header "${ROCKET} Step 4: Finalizing"

# List contents for verification
print_step "Model directory contents:"
ls -la "$FINAL_MODEL_DIR" | head -n 10
echo ""

# Clean up decrypted OCI artifacts to save ramdisk space
print_step "Cleaning up temporary OCI artifacts..."
rm -rf "$DECRYPTED_DIR"
print_success "Cleanup complete"
echo ""

print_step "Ramdisk usage:"
df -h "$MODEL_DIR"
echo ""

print_header "${GREEN}${CHECK} SUCCESS ${CHECK}${RESET}"
print_success "Model decrypted and ready in TEE ramdisk!"
print_info "Location: ${FINAL_MODEL_DIR}"
echo -e "${BOLD}${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}\n"
