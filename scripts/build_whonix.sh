#!/bin/bash

# --- Strict Mode & Error Handling ---
# Exit immediately if a command exits with a non-zero status.
set -e
# Treat unset variables as an error.
set -u
# Prevent errors in pipelines from being masked.
set -o pipefail

# --- Configuration ---
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
PROJECT_ROOT=$( cd -- "${SCRIPT_DIR}/.." &> /dev/null && pwd )

# Load settings from config file
CONFIG_FILE="${PROJECT_ROOT}/config.env"
if [[ -f "${CONFIG_FILE}" ]]; then
  source "${CONFIG_FILE}"
  echo "Loaded configuration from ${CONFIG_FILE}"
else
  echo "ERROR: Configuration file ${CONFIG_FILE} not found."
  exit 1
fi

# Validate required configuration variables
: "${WHONIX_TAG:?WHONIX_TAG must be set in config.env}"
: "${VM_NAME:?VM_NAME must be set in config.env}"
: "${VM_USER:?VM_USER must be set in config.env}"
: "${VM_IP:?VM_IP must be set in config.env}"
: "${SHARED_FOLDER_PATH:?SHARED_FOLDER_PATH must be set in config.env (Mac path for reference)}"
# VM_SHARED_FOLDER_MOUNT is no longer used for copy, just as a placeholder in config
: "${VM_SHARED_FOLDER_MOUNT:?VM_SHARED_FOLDER_MOUNT must be set in config.env (VM path placeholder, e.g., /tmp)}"
: "${VM_TIMEZONE:?VM_TIMEZONE must be set in config.env (e.g., Asia/Kolkata)}"

LOG_FILE="${PROJECT_ROOT}/logs/build_$(date +%Y%m%d_%H%M%S).log"
GATEWAY_BUILD_CMD="./derivative-maker --flavor whonix-gateway-xfce --target utm --arch arm64 --tb open --repo true --vmsize 15G"
WORKSTATION_BUILD_CMD="./derivative-maker --flavor whonix-workstation-xfce --target utm --arch arm64 --tb open --repo true --vmsize 25G"
# Derive filename pattern from tag (removes '-stable' if present)
GATEWAY_ARTIFACT_PATTERN="Whonix-Gateway-Xfce-${WHONIX_TAG%%-stable}.utm.tar.gz"

# --- Logging ---
# Redirect all output to log file and screen
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "=========================================================="
echo "Starting Whonix Build Automation - $(date)"
echo "Using Whonix Tag: ${WHONIX_TAG}"
echo "Target VM: ${VM_USER}@${VM_IP}"
echo "Log File: ${LOG_FILE}"
echo "NOTE: Automatic artifact copying via Shared Folder is DISABLED."
echo "Manual transfer using Python server will be required."
echo "=========================================================="

# --- Function Definitions ---

# Function to run commands remotely via SSH
run_ssh() {
  echo "--- Running on VM: $* ---"
  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "${VM_USER}@${VM_IP}" "$@"
  local status=$?
  if [ $status -ne 0 ]; then
    echo "ERROR: SSH command failed with status $status: $*" >&2
    exit $status
  fi
  echo "--- Command successful ---"
}

# Function to run multiple commands remotely via SSH HereDoc
run_ssh_block() {
  echo "--- Running block on VM ---"
  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "${VM_USER}@${VM_IP}" << HEREDOC
    # Exit immediately if a command exits with a non-zero status within the VM
    set -e
    echo "--- Inside VM ---"
    $@
    echo "--- Exiting VM ---"
HEREDOC
  local status=$?
  if [ $status -ne 0 ]; then
    echo "ERROR: SSH block failed with status $status" >&2
    exit $status
  fi
  echo "--- Block successful ---"
}

# --- Step 1: Check VM Accessibility ---
echo "Step 1: Checking VM Accessibility..."
run_ssh "echo 'SSH connection successful.'"
echo "VM is accessible."

# --- Step 2: Configure Build VM ---
echo "Step 2: Configuring Build VM..."
run_ssh_block "
  echo 'Updating system...'
  sudo apt-get update && sudo apt-get full-upgrade -y

  echo 'Installing essential dependencies (NO apt-cacher-ng!)...'
  # Purge just in case it got installed somehow
  sudo apt-get purge apt-cacher-ng -y || true # Ignore error if not installed
  # Install required tools, ensure python3 and curl are present for manual transfer
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    spice-vdagent spice-webdavd dosfstools git time curl lsb-release dpkg-dev fakeroot \
    fasttrack-archive-keyring safe-rm extrepo-offline-data gpg nano python3 curl

  echo 'Configuring passwordless sudo...'
  echo '%sudo ALL=(ALL:ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/99-passwordless-build

  echo 'Setting timezone...'
  sudo timedatectl set-timezone ${VM_TIMEZONE}

  echo 'Cleaning up old build artifacts (if any)...'
  rm -rf derivative-maker derivative-binary

  echo 'VM Configuration complete.'
"
echo "VM configuration finished."

# --- Step 3: Clone and Verify Source Code ---
echo "Step 3: Cloning and Verifying Whonix Source Code..."
run_ssh_block "
  echo 'Cloning derivative-maker repository (${WHONIX_TAG})...'
  git clone --depth=1 --branch \"${WHONIX_TAG}\" --jobs=4 --recurse-submodules --shallow-submodules https://github.com/Whonix/derivative-maker.git

  cd derivative-maker

  echo 'Importing Whonix signing key...'
  curl -s https://www.whonix.org/keys/derivative.asc -o derivative.asc
  gpg --import derivative.asc

  echo 'Verifying key fingerprint...'
  # Capture output and check fingerprint - Exit if mismatch
  FINGERPRINT_OUTPUT=\$(gpg --fingerprint 916B8D99C38EAF5E8ADC7A2A8D66066A2EEACCDA)
  EXPECTED_FINGERPRINT='916B 8D99 C38E AF5E 8ADC  7A2A 8D66 066A 2EEA CCDA' # Note double space might occur
  # Normalize spaces for comparison
  NORMALIZED_OUTPUT=\$(echo \"\$FINGERPRINT_OUTPUT\" | tr -s ' ')
  NORMALIZED_EXPECTED=\$(echo \"\$EXPECTED_FINGERPRINT\" | tr -s ' ')
  if ! echo \"\$NORMALIZED_OUTPUT\" | grep -q \"\$NORMALIZED_EXPECTED\"; then
    echo 'ERROR: GPG Key Fingerprint Mismatch!' >&2
    echo \"Expected: \$NORMALIZED_EXPECTED\" >&2
    echo \"Got: \$NORMALIZED_OUTPUT\" >&2
    exit 1
  fi
  echo 'Fingerprint verified.'

  echo 'Verifying git tag signature...'
  # Check exit code of verify-tag - Exit if bad signature
  if ! git verify-tag \"${WHONIX_TAG}\"; then
     echo 'ERROR: Git tag verification failed!' >&2
     exit 1
  fi
  echo 'Git tag verified.'
"
echo "Source code downloaded and verified."

# --- Step 4: Build Whonix ---
echo "Step 4: Starting Whonix Build..."

echo "Checking if Gateway artifact needs to be copied/built..."
# Check if the Gateway artifact exists on the Mac side (in the location specified in config)
GATEWAY_ARTIFACT_HOST_PATH="${SHARED_FOLDER_PATH}/${GATEWAY_ARTIFACT_PATTERN}"
if [ -f "${GATEWAY_ARTIFACT_HOST_PATH}" ]; then
  echo "Gateway artifact found on host at ${GATEWAY_ARTIFACT_HOST_PATH}."
  echo "Will transfer and extract for Workstation build using Python server method."

  # Prepare VM directory
  run_ssh_block "
    echo 'Preparing environment for Workstation build...'
    mkdir -p ~/derivative-binary
    cd ~/derivative-binary
    echo 'Ready for Gateway artifact transfer.'
  "

  # --- Manual Step: Transfer Gateway from Mac to VM ---
  echo "----------------------------------------------------------"
  echo "--- ACTION REQUIRED: Transfer Gateway Artifact to VM ---"
  echo "----------------------------------------------------------"
  echo "1. On your Mac, open a NEW Terminal window."
  echo "2. Navigate to the folder containing your Gateway artifact:"
  echo "   cd \"${SHARED_FOLDER_PATH}\""
  echo "3. Start the Python web server:"
  echo "   python3 -m http.server"
  MAC_IP=$(ipconfig getifaddr en0 || ipconfig getifaddr en1 || echo "<YOUR_MAC_IP>") # Get Mac IP, fallback
  echo "   (Your Mac's IP address appears to be: ${MAC_IP})"
  echo ""
  echo "4. In the VM's terminal (where this script is running), the following commands will be executed:"
  echo "   cd ~/derivative-binary"
  echo "   curl -f -O \"http://${MAC_IP}:8000/${GATEWAY_ARTIFACT_PATTERN}\""
  echo "   tar -xzvf \"${GATEWAY_ARTIFACT_PATTERN}\""
  echo ""
  echo "Press ENTER here ONLY AFTER the Python server is running on your Mac..."
  read -p "" DUMMY_VAR

  # Download and extract on VM
  run_ssh_block "
    cd ~/derivative-binary
    echo 'Downloading Gateway artifact from Mac (http://${MAC_IP}:8000)...'
    # Use curl with failure flag -f
    if ! curl -f -O \"http://${MAC_IP}:8000/${GATEWAY_ARTIFACT_PATTERN}\"; then
      echo \"ERROR: Failed to download Gateway artifact. Is Python server running? Is IP correct?\" >&2
      exit 1
    fi

    echo 'Extracting Gateway artifact...'
    tar -xzvf \"${GATEWAY_ARTIFACT_PATTERN}\"
    echo 'Gateway artifact prepared.'
    cd ~ # Go back to home dir
  "
  echo "----------------------------------------------------------"
  echo "--- ACTION REQUIRED: Stop Python Server on Mac ---"
  echo "----------------------------------------------------------"
  echo "You can now stop the Python server running on your Mac (Ctrl+C)."
  echo "Press ENTER here to continue the build..."
  read -p "" DUMMY_VAR
  # --- End Manual Step ---

else
  echo "Gateway artifact NOT found at ${GATEWAY_ARTIFACT_HOST_PATH}"
  echo "Building Gateway first..."
  run_ssh_block "
    cd derivative-maker
    echo 'Executing Gateway build command...'
    # !!! BASIC ERROR HANDLING: Check exit code. Real handling needs parsing.
    if ! ${GATEWAY_BUILD_CMD}; then
      echo 'ERROR: Gateway build failed!' >&2
      # Here you could add logic to parse logs or retry
      exit 1
    fi
    echo 'Gateway build completed.'
    cd ~
  "
  echo "Gateway build finished. Artifact is in ~/derivative-binary/ on the VM."
  echo "You will need to transfer it manually later using Python server."
fi

echo "Building Workstation..."
run_ssh_block "
  cd derivative-maker
  echo 'Executing Workstation build command...'
  # Add override config file to disable apt-cacher-ng logic explicitly
  sudo mkdir -p /etc/buildconfig-dist.d
  sudo tee /etc/buildconfig-dist.d/50_no_apt_cache.conf > /dev/null << 'EOF_CONF'
# Disable apt-cacher-ng usage forcefully
export apt_cacher_ng_opts=\"\"
export APTGETOPT_ALT=\"\"
EOF_CONF
  echo 'Applied build config override to disable apt-cacher-ng.'

  # !!! BASIC ERROR HANDLING: Check exit code. Real handling needs parsing.
  # This is where the 1100, 1200, 1300, 3500, dm-prepare-release errors happen.
  # A truly robust script would parse the output here and attempt fixes.
  if ! ${WORKSTATION_BUILD_CMD}; then
      echo 'ERROR: Workstation build failed!' >&2
      # Check for specific known errors based on exit code or log parsing
      # Example (very basic):
      # if grep -q "ERROR: An issue in ./build-steps.d/1200_prepare-build-machine" ${LOG_FILE}; then
      #    echo "Detected 1200 error, suggest manual fix using 'S' option..."
      # fi
      exit 1
  fi
  echo 'Workstation build completed.'
  cd ~
"

echo "Whonix build process finished successfully inside VM."

# --- Step 5: Manual Transfer Required ---
echo "=========================================================="
echo "--- ACTION REQUIRED: Manual File Transfer ---"
echo "=========================================================="
echo "The build artifacts (Gateway and/or Workstation .utm.tar.gz files)"
echo "are located in the '~/derivative-binary/' directory inside the VM (${VM_IP})."
echo ""
echo "To transfer them to your Mac:"
echo "1. In the VM terminal (use SSH or UTM console), run:"
echo "   cd ~/derivative-binary && python3 -m http.server 8000" # Explicitly use port 8000
echo "2. On your Mac, open a web browser and go to:"
echo "   http://${VM_IP}:8000"
echo "3. Download the .utm.tar.gz file(s) to '${SHARED_FOLDER_PATH}'."
echo "4. When downloads are complete, stop the server in the VM (Ctrl+C)."
echo ""
echo "Press ENTER here after you have MANUALLY transferred the files..."
read -p "" DUMMY_VAR

# --- Step 6: Final Steps on Mac ---
echo "Step 6: Processing build artifacts on Mac (Assumes manual download complete)..."
echo "Looking for downloaded artifacts in ${SHARED_FOLDER_PATH}"
cd "${SHARED_FOLDER_PATH}"

echo "Decompressing artifacts..."
DECOMPRESSED_COUNT=0
for archive in Whonix-*-Xfce-*.utm.tar.gz; do
  if [ -f "$archive" ]; then
    echo "Decompressing $archive..."
    tar -xzvf "$archive"
    DECOMPRESSED_COUNT=$((DECOMPRESSED_COUNT + 1))
    # Optional: Remove archive after extraction
    # rm "$archive"
  fi
done

if [ $DECOMPRESSED_COUNT -eq 0 ]; then
  echo "Warning: No .utm.tar.gz files found in ${SHARED_FOLDER_PATH} to decompress."
fi

echo "Attempting to import into UTM (requires user interaction)..."
# Find the .utm directories
IMPORT_COUNT=0
find . -name "Whonix-*-Xfce.utm" -maxdepth 1 -print0 | while IFS= read -r -d $'\0' utm_bundle; do
  echo "Opening $utm_bundle for import..."
  # Use 'open' command on macOS to trigger UTM import
  open "$utm_bundle"
  IMPORT_COUNT=$((IMPORT_COUNT + 1))
done

if [ $IMPORT_COUNT -eq 0 ]; then
   echo "Warning: No .utm bundles found in ${SHARED_FOLDER_PATH} to import."
fi


echo "=========================================================="
echo "Whonix Build Automation Finished - $(date)"
echo "Please confirm manual file transfer, decompression, and UTM import."
echo "Then follow the first boot procedure."
echo "Full log available at: ${LOG_FILE}"
echo "=========================================================="
exit 0