CLAB = clab-frr-bgp
LOG_FILE = setup.log
VENV_DIR = .venv
REQ_FILE = requirements.txt

define log
    echo "[$(shell date '+%Y-%m-%d %H:%M:%S')] $1" >> $(LOG_FILE)
endef

.PHONY: initialize-log
initialize-log:
	@echo -n "" > $(LOG_FILE)

.PHONY: initialize-virtual-environment
initialize-virtual-environment: initialize-log
	@if [ ! -d $(VENV_DIR) ]; then \
		$(call log,Creating virtual environment...); \
		python3 -m venv $(VENV_DIR) >> $(LOG_FILE) 2>&1; \
		$(call log,Installing requirements in virtual environment...); \
		$(VENV_DIR)/bin/pip install -r $(REQ_FILE) >> $(LOG_FILE) 2>&1; \
	else \
		$(call log,Virtual environment already exists.); \
	fi

.PHONY: lab
lab: initialize-virtual-environment
	@$(call log,Deploying ContainerLAB topology...)
	@sudo clab deploy --topo lab.yml >> $(LOG_FILE) 2>&1
	@sleep 5
	@$(call log,ContainerLAB topology successfully deployed.)

.PHONY: configure
configure: lab
	@$(call log,Starting configuration...)
	@echo "Configuration complete. Check 'setup.log' for detailed output."

all: configure

.PHONY: inspect
inspect:
	@sudo clab inspect --topo lab.yml

.PHONY: isp-a-r1
isp-a-r1:
	docker exec -it clab-frr-bgp-isp_a_r1 vtysh

.PHONY: isp-b-r1
isp-b-r1:
	docker exec -it clab-frr-bgp-isp_b_r1 vtysh

.PHONY: tsp-a-r1
tsp-a-r1:
	docker exec -it clab-frr-bgp-tsp_a_r1 vtysh

.PHONY: tsp-a-r2
tsp-a-r2:
	docker exec -it clab-frr-bgp-tsp_a_r2 vtysh

.PHONY: tsp-a-r3
tsp-a-r3:
	docker exec -it clab-frr-bgp-tsp_a_r3 vtysh

.PHONY: cust-a-r1
cust-a-r1:
	docker exec -it clab-frr-bgp-cust_a_r1 vtysh

.PHONY: red
red:
	docker exec -it clab-frr-bgp-customer_red bash

.PHONY: blue
blue:
	docker exec -it clab-frr-bgp-customer_blue bash

.PHONY: green
green:
	docker exec -it clab-frr-bgp-customer_green bash

.PHONY: pink
pink:
	docker exec -it clab-frr-bgp-customer_pink bash

.PHONY: clean
clean: initialize-log
	@$(call log,Cleaning up...)
	@sudo clab destroy --cleanup --topo lab.yml >> $(LOG_FILE) 2>&1
	@$(call log,Cleaning complete.)
	@echo "Cleaning complete. Check 'setup.log' for detailed output."
