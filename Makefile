# Constants
CLAB = clab-frr-bgp
LOG_FILE = setup.log

# Functions
define log
    echo "[$(shell date '+%Y-%m-%d %H:%M:%S')] $1" >> $(LOG_FILE)
endef

define exec_vtysh
	docker exec -it clab-frr-bgp-$1 vtysh
endef

define exec_shell
	docker exec -it clab-frr-bgp-$1 sh
endef

# ContainerLAB life cycle
.PHONY: initialize-log
initialize-log:
	@echo -n "" > $(LOG_FILE)

.PHONY: lab
lab: initialize-log
	@$(call log,Deploying ContainerLAB topology...)
	@sudo clab deploy --topo lab.yml >> $(LOG_FILE) 2>&1
	@sleep 5
	@$(call log,ContainerLAB topology successfully deployed.)

.PHONY: configure
configure: lab
	@$(call log,Starting configuration...)
	@echo "Configuration complete. Check 'setup.log' for detailed output."

all: configure

.PHONY: clean
clean: initialize-log
	@$(call log,Cleaning up...)
	@sudo clab destroy --cleanup --topo lab.yml >> $(LOG_FILE) 2>&1
	@$(call log,Cleaning complete.)
	@echo "Cleaning complete. Check 'setup.log' for detailed output."

# Interacting with ContainerLAB components
.PHONY: inspect
inspect:
	@sudo clab inspect --topo lab.yml

.PHONY: isp-a-r1 isp-b-r1 tsp-a-r1 tsp-a-r2 tsp-a-r3 cust-a-r1
isp-a-r1 isp-b-r1 tsp-a-r1 tsp-a-r2 tsp-a-r3 cust-a-r1:
	$(call exec_vtysh,$(@))

.PHONY: red blue green pink
red blue green pink:
	$(call exec_shell,$(@))

# BMP pipeline (gobmp -> kafka -> clickhouse -> grafana)
.PHONY: bmp ch kafka-ui
bmp:
	@for n in tsp-a-r1 tsp-a-r2 tsp-a-r3; do echo "== $$n"; docker exec $(CLAB)-$$n vtysh -c "show bmp" | grep -E ":5000 "; done

ch:
	docker exec -it $(CLAB)-clickhouse clickhouse-client --database bmp

kafka-ui:
	@echo "Kafka UI: http://localhost:9000   Grafana: http://localhost:3000 (dashboard 'BGP Peering — BMP')"

# CUST-A RTBH scenarios (cust-a-r1 signals 64514:666 to tsp-a-r3)
RTBH = ./scripts/cust-a-rtbh.sh
.PHONY: rtbh-status rtbh-prefix-on rtbh-prefix-off rtbh-network-on rtbh-network-off rtbh-host-on rtbh-host-off
rtbh-status:
	@$(RTBH) status

rtbh-prefix-on rtbh-prefix-off rtbh-network-on rtbh-network-off rtbh-host-on rtbh-host-off:
	@$(RTBH) $(word 2,$(subst -, ,$@)) $(word 3,$(subst -, ,$@))
