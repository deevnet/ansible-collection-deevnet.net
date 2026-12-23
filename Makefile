.PHONY: help default deps deps-force build check install-dev install-user rebuild publish \
        dns dhcp switch opnsense proxmox-net wireless \
        backup-router backup-wireless seal-backups \
        router-spare-config router-spare-wipe \
        preflight postcheck \
        migration-opnsense-vlans migration-switch-vlans migration-switch-trunk \
        migration-opnsense-assign migration-opnsense-temp-fw \
        migration-switch-mgmt-ip migration-builder-network migration-builder-port-move \
        migration-switch-test-port migration-opnsense-dhcp \
        migration-opnsense-interfaces migration-opnsense-firewall \
        migration-switch-access-ports migration-switch-trunk-pvid \
        list clean-deps clean-project deep-clean all

# ---------- Config ----------
COLLECTION_NAME ?= deevnet-net
REQS           ?= collections/requirements.yml
DEPS_STAMP     ?= .deps.stamp

# ---------- Migration log capture ----------
MIGRATION_LOG_DIR ?= ./migration-logs
MIGRATION_TS      = $(shell date +%Y%m%d-%H%M%S)

# Post-cutover migration inventory (target IPs).
# Inventory promotion (Step 11) is done, so dvntm carries the target IPs and the
# staging directory it was promoted from no longer exists. Override only to point
# at some other inventory.
MIGRATION_INV     ?= ../ansible-inventory-deevnet.mobile/mobile

# ---------- Device backups ----------
# The opnsense_backup and omada_backup roles stage each device's backup, in
# plaintext, here, at the end of every run that writes to it; scripts/seal-backups.py
# seals them into the inventory repository under backups/$(SITE)/<host>/ and
# deletes the plaintext. A backup unchanged since the one committed is not rewritten.
BACKUP_STAGE   ?= $(HOME)/.cache/deevnet/backup-stage
INVENTORY_REPO ?= ../ansible-inventory-deevnet.mobile
SITE           ?= mobile
STAGE_ARG       = -e opnsense_backup_stage_dir="$(BACKUP_STAGE)" -e omada_backup_stage_dir="$(BACKUP_STAGE)"
SEAL_BACKUPS    = python3 -I scripts/seal-backups.py \
                    --stage "$(BACKUP_STAGE)" --inventory "$(INVENTORY_REPO)" --site "$(SITE)"
# Run a play, then seal what it staged whether or not it succeeded, keeping the
# play's exit status.
SEAL_AFTER      = rc=$$?; $(SEAL_BACKUPS) || rc=$$((rc ? rc : 1)); exit $$rc

# ---------- Spare core router ----------
# router-spare-config writes the router's vaulted config.xml to a USB stick, its
# ports renamed for the new box, for the OPNsense installer's configuration
# importer. HOST is the router whose backup is used; IFMAP renames its ports.
HOST  ?= dv02cor002p01
IFMAP ?= re0=igc0 re1=igc1
DEV   ?=

# Extra ansible-playbook arguments, passed through by the migration targets that
# support it. Used to turn on a role's apply switch for one run without putting
# it in inventory, e.g. EXTRA_ARGS="-e firewall_apply=true".
EXTRA_ARGS        ?=

# User-level collections (shared across repos)
USER_COLLECTIONS_PATH    ?= $(HOME)/.ansible/collections

# Project-local collections (this repo only)
PROJECT_COLLECTIONS_PATH ?= ./.ansible/collections

default: help

help:
	@printf "%s\n" \
"Targets:" \
"" \
"  deps" \
"      Install Python packages (requirements.txt) and Galaxy collections (~/.ansible/collections)" \
"      Only runs when requirements files change" \
"" \
"  deps-force" \
"      Force reinstall Python packages and Galaxy collections" \
"" \
"  build" \
"      Build the local collection into a versioned .tar.gz artifact" \
"" \
"  check" \
"      Syntax-check every playbook, with no inventory or vault (CI runs this)" \
"" \
"  install-dev" \
"      Build and install the collection into ./.ansible/collections (this repo only)" \
"" \
"  install-user" \
"      Build and install the collection into ~/.ansible/collections (for other repos)" \
"" \
"  publish" \
"      deps + build + install-user (user-level publish, not system-wide)" \
"" \
"  rebuild" \
"      deps + install-dev" \
"" \
"  dns" \
"      Configure OPNsense DNS, then back up the router (decrypt inventory vault files first: cd ansible-inventory-deevnet.mobile && make unvault)" \
"" \
"  dhcp" \
"      Configure OPNsense DHCP static reservations, then back up the router (decrypt inventory vault files first: cd ansible-inventory-deevnet.mobile && make unvault)" \
"" \
"  opnsense" \
"      Configure the OPNsense core router (full stack), then back up the router" \
"" \
"  backup-router" \
"      Back up the core router's config.xml into the inventory, vault-encrypted (asks for the" \
"      vault password once). Commit the file it names through a pull request." \
"" \
"  backup-wireless" \
"      Back up the Omada controller's settings into the inventory, vault-encrypted. Commit the" \
"      file it names through a pull request." \
"" \
"  router-spare-config DEV=/dev/sdX [IFMAP='re0=igc0 re1=igc1'] [HOST=dv02cor002p01]" \
"      Write the router's vaulted config.xml, from the inventory's origin/main, to a USB stick for" \
"      the OPNsense installer's configuration importer, its ports renamed per IFMAP. Erases the" \
"      stick (asks to confirm). The plaintext goes only to the stick: wipe it after the import." \
"" \
"  router-spare-wipe DEV=/dev/sdX" \
"      Zero a stick router-spare-config wrote, once the router has imported it" \
"" \
"  seal-backups" \
"      Encrypt backups staged by a raw ansible-playbook run or an interrupted one, and delete" \
"      the plaintext. Every make target that writes to the router or controller does this itself." \
"" \
"  switch" \
"      Configure switch VLANs over the CLI - standalone switches only; break-glass once a switch" \
"      is controller-managed (ADR-0009). Decrypt inventory vault files first." \
"" \
"  wireless [APPLY=1] [ADOPT=1]" \
"      Site wireless from inventory through the Omada Open API (ADR-0009): LAN networks, PPSK" \
"      profiles, SSIDs and the AP. Plans without writing by default; APPLY=1 writes, ADOPT=1 also" \
"      adopts a pending AP, and either backs up the controller afterwards. Decrypt inventory vault" \
"      files first." \
"" \
"  proxmox-net [TAGS=...]" \
"      Configure a tenant hypervisor's bridge and VLAN sub-interfaces via the PVE API." \
"      Defaults to TAGS=interfaces (additive). Then TAGS=mgmt-routing, then" \
"      TAGS=default-route - see roles/proxmox_node_network/README.md" \
"" \
"  preflight                      Run pre-migration connectivity and readiness checks (read-only)" \
"  postcheck                      Run post-migration validation checks (read-only)" \
"" \
"  migration-opnsense-vlans       Phase 1: Create VLAN interfaces on OPNsense" \
"  migration-switch-vlans        Phase 2: Create VLANs in switch database" \
"  migration-switch-trunk        Phase 3: Configure trunk uplink to router" \
"  migration-opnsense-assign    Step 5a: Assign VLAN devices to OPNsense interfaces + configure IPs" \
"  migration-opnsense-temp-fw   Step 5a2: Temp pass-all firewall rules on VLAN interfaces" \
"  migration-switch-mgmt-ip     Step 5b: Add VLAN 99 mgmt IP to switch (dual-homed)" \
"  migration-builder-network   Step 5c: Configure builder eth0 for target VLAN (expects BUILDER_CURRENT_IP)" \
"  migration-builder-port-move Step 5d: Move builder port to VLAN 99 (temp IP workaround)" \
"  migration-switch-test-port    Phase 4: Move one port to test VLAN" \
"  migration-opnsense-dhcp       Phase 5: Configure DHCP for new subnets" \
"  migration-opnsense-interfaces Phase 6: Assign IPs to VLAN interfaces" \
"  migration-opnsense-firewall   Phase 7: Configure inter-VLAN firewall rules" \
"  migration-switch-access-ports Phase 8: Move remaining ports to VLANs" \
"  migration-switch-trunk-pvid  Phase 9: Set trunk PVID to blackhole (after OPNsense interfaces)" \
"" \
"  Migration logs are captured in $(MIGRATION_LOG_DIR)/ with timestamps." \
"" \
"  list" \
"      Show installed collections in project and user paths" \
"" \
"  clean-deps" \
"      Remove dependency stamp (forces deps next time)" \
"" \
"  clean-project" \
"      Remove project-local collection install" \
"" \
"  deep-clean" \
"      Remove project + user collections and deps stamp"

# ---------- Deps ----------
$(DEPS_STAMP): $(REQS) requirements.txt
	python3 -m pip install --user -q -r requirements.txt
	ansible-galaxy collection install -r "$(REQS)" -p "$(USER_COLLECTIONS_PATH)"
	touch "$(DEPS_STAMP)"

deps: $(DEPS_STAMP)

deps-force:
	python3 -m pip install --user -q -r requirements.txt
	ansible-galaxy collection install -r "$(REQS)" --force -p "$(USER_COLLECTIONS_PATH)"
	touch "$(DEPS_STAMP)"

# ---------- Build ----------
build:
	ansible-galaxy collection build --force

# ---------- Check ----------
# Every playbook, parsed against localhost alone: no inventory, no vault.
check:
	@set -e; for p in $$(find playbooks -name '*.yml' | sort); do \
	  echo "syntax-check $$p"; \
	  ANSIBLE_HOST_PATTERN_MISMATCH=ignore ANSIBLE_LOCALHOST_WARNING=false \
	    ansible-playbook -i localhost, --syntax-check "$$p" >/dev/null; \
	done

# ---------- Install lanes ----------
install-dev: build
	@mkdir -p "$(PROJECT_COLLECTIONS_PATH)"
	@tarball="$$(ls -1t "$(COLLECTION_NAME)"-*.tar.gz 2>/dev/null | head -1)"; \
	test -n "$$tarball"; \
	echo "Installing tarball (dev): $$tarball"; \
	ansible-galaxy collection install "$$tarball" --force -p "$(PROJECT_COLLECTIONS_PATH)"

install-user: build
	@mkdir -p "$(USER_COLLECTIONS_PATH)"
	@tarball="$$(ls -1t "$(COLLECTION_NAME)"-*.tar.gz 2>/dev/null | head -1)"; \
	test -n "$$tarball"; \
	echo "Installing tarball (user): $$tarball"; \
	ansible-galaxy collection install "$$tarball" --force -p "$(USER_COLLECTIONS_PATH)"

# ---------- Workflows ----------
rebuild: deps install-dev

publish: deps install-user
	@echo "Published $(COLLECTION_NAME) to $(USER_COLLECTIONS_PATH)"

dns: install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/dns.yml $(STAGE_ARG); $(SEAL_AFTER)

dhcp: install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/dhcp.yml $(STAGE_ARG); $(SEAL_AFTER)

proxmox-net: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/proxmox-node-network.yml $(if $(TAGS),--tags $(TAGS),--tags interfaces)

opnsense: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/opnsense.yml $(STAGE_ARG); $(SEAL_AFTER)

# ---------- Device backups ----------
backup-router: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/opnsense-backup.yml $(STAGE_ARG)
	@$(SEAL_BACKUPS)

backup-wireless: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/omada-backup.yml $(STAGE_ARG)
	@$(SEAL_BACKUPS)

seal-backups:
	@$(SEAL_BACKUPS)

router-spare-config:
	@test -n "$(DEV)" || { echo "Give the USB stick: make router-spare-config DEV=/dev/sdX"; exit 2; }
	@python3 -I scripts/router-spare-config.py --device "$(DEV)" \
	  --inventory "$(INVENTORY_REPO)" --site "$(SITE)" --host "$(HOST)" \
	  $(foreach m,$(IFMAP),--map $(m))

router-spare-wipe:
	@test -n "$(DEV)" || { echo "Give the USB stick: make router-spare-wipe DEV=/dev/sdX"; exit 2; }
	@python3 -I scripts/router-spare-config.py --device "$(DEV)" --wipe

# Holding a segment out of a run (omada_segment_skip) stays a raw ansible-playbook
# invocation - see the playbook header. It is exceptional, and its JSON quoting
# does not survive a make variable intact.
wireless: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/omada-wireless.yml $(STAGE_ARG) \
	  $(if $(APPLY),-e omada_apply=true,) $(if $(ADOPT),-e omada_apply=true -e omada_adopt=true,); \
	  $(SEAL_AFTER)



# ---------- Inspection ----------
list:
	@echo "== Project collections ($(PROJECT_COLLECTIONS_PATH)) =="
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH)" ansible-galaxy collection list || true
	@echo
	@echo "== User collections ($(USER_COLLECTIONS_PATH)) =="
	@ANSIBLE_COLLECTIONS_PATH="$(USER_COLLECTIONS_PATH)" ansible-galaxy collection list || true

# ---------- Cleanup ----------
clean-deps:
	rm -f "$(DEPS_STAMP)"

clean-project:
	rm -rf "$(PROJECT_COLLECTIONS_PATH)"

deep-clean: clean-project
	rm -rf "$(USER_COLLECTIONS_PATH)"
	rm -f "$(DEPS_STAMP)"

# ---------- Switch ----------
switch: deps install-dev
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/switch-vlans.yml

# ---------- Pre-flight ----------
preflight: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/00-preflight.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-preflight.log"

# ---------- Post-migration validation ----------
postcheck: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/99-postcheck.yml \
	  -i "$(MIGRATION_INV)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-postcheck.log"

# ---------- Migration (run in sequence, see migration runbook) ----------
# Migration targets use the default inventory (dvntm) which has target VLAN
# definitions layered in with current host IPs. After migration completes,
# dvntm-new (with target IPs) replaces dvntm (Phase 7).
migration-opnsense-vlans: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/01-opnsense-vlans.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-vlans.log"

migration-switch-vlans: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/02-switch-vlans.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-vlans.log"

migration-switch-trunk: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/03-switch-trunk.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-trunk.log"

migration-opnsense-temp-fw: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05e-opnsense-temp-firewall.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-temp-fw.log"

migration-builder-port-move: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05d-builder-port-move.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-builder-port-move.log"

migration-builder-network: deps install-dev
	@echo "Ensuring deevnet.builder collection is installed..."
	@cd ../ansible-collection-deevnet.builder && make publish
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05b-builder-network.yml \
	  -i "$(MIGRATION_INV)" \
	  -e "ansible_host=$(BUILDER_CURRENT_IP)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-builder-network.log"; true

migration-opnsense-assign: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05-opnsense-assign-interfaces.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-assign.log"

migration-switch-mgmt-ip: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05a-switch-dual-mgmt.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-mgmt-ip.log"

migration-switch-test-port: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/04-switch-test-port.yml 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-test-port.log"

migration-opnsense-dhcp: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/05-opnsense-dhcp.yml \
	  -i "$(MIGRATION_INV)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-dhcp.log"

migration-opnsense-interfaces: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/06-opnsense-interfaces.yml \
	  -i "$(MIGRATION_INV)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-interfaces.log"

# The role reports and writes nothing by default. To apply:
#   make migration-opnsense-firewall EXTRA_ARGS="-e firewall_apply=true"
# and, for a one-off reconcile that also removes undeclared rules:
#   ... EXTRA_ARGS="-e firewall_apply=true -e firewall_delete_unmanaged=true"
# Deletion is never set in inventory. pipefail is set because the log is piped
# through tee, which would otherwise mask a failed play as a successful make.
# An apply ends by staging a backup; it is sealed after the play, pass or fail.
migration-opnsense-firewall: SHELL := /bin/bash
migration-opnsense-firewall: .SHELLFLAGS := -o pipefail -c
migration-opnsense-firewall: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/07-opnsense-firewall.yml \
	  -i "$(MIGRATION_INV)" $(STAGE_ARG) $(EXTRA_ARGS) 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-opnsense-firewall.log"; $(SEAL_AFTER)

migration-switch-access-ports: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/08-switch-access-ports.yml \
	  -i "$(MIGRATION_INV)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-access-ports.log"

migration-switch-trunk-pvid: deps install-dev
	@mkdir -p "$(MIGRATION_LOG_DIR)"
	@ANSIBLE_COLLECTIONS_PATH="$(PROJECT_COLLECTIONS_PATH):$(USER_COLLECTIONS_PATH)" \
	  ansible-playbook playbooks/migration/09-switch-trunk-pvid.yml \
	  -i "$(MIGRATION_INV)" 2>&1 \
	  | tee "$(MIGRATION_LOG_DIR)/$(MIGRATION_TS)-migration-switch-trunk-pvid.log"

all: rebuild dns dhcp
