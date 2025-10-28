# Whonix Build Automator for Apple Silicon Mac (UTM)

## Status: Incomplete / Work-in-Progress

This repository contains a shell script (`scripts/build_whonix.sh`) designed to automate the process of building Whonix (Gateway and Workstation) from source code for ARM64 architecture, specifically targeting Apple Silicon Macs using the UTM hypervisor and a Debian 12 build VM.

**This script is currently INCOMPLETE and requires significant work, particularly around:**

* Automating UTM VM creation and Debian installation.
* Robust error detection and handling for the `derivative-maker` script (especially for known issues like `1200_prepare-build-machine` and `dm-prepare-release`).
* Reliable interaction with the build VM via SSH.

## Objective

The goal is to provide a fully automated way to build Whonix for Apple Silicon, bypassing the manual steps and known issues (like the `apt-cacher-ng` problem) documented in various guides and forums.

## Current Structure

* `config.env`: Configuration file for VM details, Whonix version, etc. (Template provided, requires user edits).
* `scripts/build_whonix.sh`: The main automation script (requires manual VM setup and SSH keys).
* `logs/`: Directory for storing build logs.
* `downloads/`: Intended for ISOs or other downloads (currently unused).
* `output/`: Intended location on the Mac for final build artifacts (used by the script).

## Usage (Manual Steps Required)

1.  Manually create a Debian 12 ARM64 VM in UTM.
2.  Install Debian, configure timezone, user, SSH server, and passwordless sudo.
3.  Set up passwordless SSH access from your Mac to the VM.
4.  Edit `config.env` with your VM details (IP address, user, paths).
5.  Run `./scripts/build_whonix.sh`.
6.  Manually transfer build artifacts using the Python server method when prompted/instructed by the script.

**Note:** The script currently has very basic error handling and will likely fail if `derivative-maker` encounters unexpected issues.